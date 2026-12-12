// aptX Adaptive stereo HQ, host-timed A2DP. See aptx-linux spec/a2dp-integration.md
// §1, §7F, §7H, §7J and aptx-adaptive-linux caps.rs (third_party/aptx_adaptive/VERSION).
#import "A2DPCodec.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "BitrateAdapter.h"
#import "PCMSource.h"
#include "bb_aptx_adaptive.h"

// Offsets include the two media codec bytes before the 40-byte vendor body.
enum {
    kElementSize = 42, kRates = 8, kChannels = 9, kLatency = 10, kExtension = 17, kFeatures = 18,
    kRate44100 = 0x08, kRate48000 = 0x10, kRate96000 = 0x20, kRate44100Alt = 0x40,
    kHost = 0x02, kStereo = 0x02, kJointStereo = 0x08, kSink22 = 0x80, kHostHQ = 0xA3,
};

static uint8_t Frequency(const uint8_t *caps, double rate) {
    uint8_t rates = caps[kRates];
    if (rate == 48000) return rates & kRate48000;
    if (caps[kExtension] != 1) return 0;
    if (rate == 96000) return rates & kRate96000;
    // A 2.2 sink can expect an R3 lossless stream at 44.1 kHz. Stay on the R2 path.
    if (rate != 44100 || (caps[kFeatures] & kSink22)) return 0;
    return (rates & kRate44100) ?: (rates & kRate44100Alt);
}

@interface AptXAdaptiveEncoder : NSObject <A2DPEncoder>
- (instancetype)initWithRate:(uint32_t)rate r2:(BOOL)r2 options:(CodecOptions *)options;
@end

@implementation AptXAdaptiveEncoder {
    BBAdaptiveEncoder *_stream;
    BitrateAdapter *_adapter;
    uint8_t _packet[12 + kBBAdaptivePayload];
}

@synthesize framesPerCall = _framesPerCall;
@synthesize rtpSequence = _sequence;
@synthesize rtpTimestamp = _timestamp;

- (instancetype)initWithRate:(uint32_t)rate r2:(BOOL)r2 options:(CodecOptions *)options {
    if ((self = [super init])) {
        BBAdaptiveFormat format;
        _stream = bb_adaptive_create(rate, r2, &format);
        if (!_stream) return nil;
        _framesPerCall = format.frames;
        NSMutableArray *ladder = [NSMutableArray array];
        for (uint32_t i = 0; i < format.tiers; i++) [ladder addObject:@(format.kbps[i])];
        // Start on level 3. The lowest row is level 2, and tier zero is the highest.
        _adapter = [[BitrateAdapter alloc] initWithName:@"aptX Adaptive" tierKbps:ladder startTier:(int)format.tiers - 2
                                                  key:A2DPGuardKey(CodecIDAptXAdaptive, options)];
        BBLog(@"aptX Adaptive R%d HQ: %u Hz, starting at %.0f kbps, tiers %@", r2 ? 2 : 1, rate,
              _adapter.kbps, [ladder componentsJoinedByString:@"/"]);
    }
    return self;
}

- (void)dealloc { bb_adaptive_destroy(_stream); }

- (double)bitrateKbps { return _adapter.kbps; }

- (void)tickAdaptiveBitrate:(double)seconds queueDepth:(NSUInteger)depth {
    [_adapter updateWithDepth:depth seconds:seconds];
}

- (void)braceFor:(double)seconds { [_adapter braceFor:seconds]; }

- (NSArray<NSData *> *)encode:(const uint8_t *)pcm error:(NSString **)error {
    uint32_t frames = 0;
    int length = bb_adaptive_encode(_stream, _adapter.tier, pcm, _framesPerCall * kPCMBytesPerSample,
                                    _packet + kRTPHeaderBytes, kBBAdaptivePayload, &frames);
    if (length < 0) {
        if (error) *error = @"aptX Adaptive failed to encode a packet";
        return nil;
    }
    if (!length) return @[];
    // Host mode uses the current packet's frame count with zero timing adjustment,
    // and the latency mode in SSRC. Only the sequence number is cumulative.
    _timestamp = frames;
    A2DPWriteRTPHeader(_packet, _sequence++, _timestamp, kHostHQ, NO);
    return @[[NSData dataWithBytes:_packet length:kRTPHeaderBytes + length]];
}

@end

@interface AptXAdaptiveCodec : A2DPCodec
@end

@implementation AptXAdaptiveCodec

+ (void)load { [A2DPCodec registerCodecClass:self]; }

- (CodecID)identifier { return CodecIDAptXAdaptive; }
- (NSString *)displayName { return @"aptX Adaptive"; }
- (NSString *)vendorName { return @"Qualcomm"; }
- (NSInteger)rank { return 20; }
- (BOOL)isPremium { return YES; }
- (NSArray<NSNumber *> *)badgeColors { return @[@0xE98221, @0xDB395C]; }
- (NSString *)credit { return @"aptX Adaptive encoder — thea, Prateek Mittal (AKS-Logic) · MIT"; }
- (NSString *)trademark { return @"aptX is a trademark of Qualcomm Technologies, Inc."; }
- (NSURL *)creditURL { return [NSURL URLWithString:@"https://github.com/AKS-Logic/aptx-adaptive-linux"]; }

- (NSArray<CodecPreset *> *)presets {
    return @[[CodecPreset adaptivePresetWithID:-1 kbps:646 kbps44:427 minimumKbps:204]];
}

- (NSData *)fullCapabilityElement {
    static const uint8_t element[kElementSize] = {
        0x00, 0xFF, 0xD7, 0, 0, 0, 0xAD, 0, kRate44100 | kRate48000 | kRate96000 | kHost, kStereo | kJointStereo,
        0x50, 0x64, 0x64, 0x64, 0xFF, 0xFF, 0, 1, 0x02, 0, 0, 0x0F, 2, 3, 3, 3, 0, 0xAA, 2
    };
    return [NSData dataWithBytes:element length:sizeof(element)];
}

- (BOOL)matchesElement:(NSData *)element {
    return A2DPIsVendorElement(element, kAptxAdaptiveVendorID, kAptxAdaptiveCodecID, kElementSize);
}

- (NSArray<NSNumber *> *)sampleRatesInCapability:(NSData *)element {
    if (![self matchesElement:element]) return @[];
    const uint8_t *caps = element.bytes;
    if (caps[kExtension] > 1 || !(caps[kChannels] & (kStereo | kJointStereo))) return @[];
    NSMutableArray *rates = [NSMutableArray array];
    for (NSNumber *rate in @[@44100, @48000, @96000]) {
        if (Frequency(caps, rate.doubleValue)) [rates addObject:rate];
    }
    return rates;
}

- (CodecConfiguration *)configurationForCapability:(NSData *)element sampleRate:(double)rate options:(CodecOptions *)options {
    if (![self matchesElement:element]) return nil;
    const uint8_t *caps = element.bytes;
    uint8_t bit = Frequency(caps, rate);
    if (!bit || caps[kExtension] > 1 || !(caps[kChannels] & (kStereo | kJointStereo))) return nil;
    BOOL r2 = caps[kExtension] == 1;
    NSMutableData *config = [self.fullCapabilityElement mutableCopy];
    uint8_t *bytes = config.mutableBytes;
    bytes[kRates] = bit | kHost;
    bytes[kChannels] = (caps[kChannels] & kStereo) ?: kJointStereo;
    if (r2) {
        // Source features and 24-bit mode, independent of the sink's decoder flags.
        bytes[kFeatures] = 0x92;
    } else {
        // R1 echoes the latency bounds, filling missing entries and setting the R1 terminator.
        for (int i = kLatency; i < kLatency + 6; i++) {
            if (caps[i] || i >= kLatency + 4) bytes[i] = caps[i];
        }
        bytes[kLatency] = MAX(bytes[kLatency], 0x50);
        memset(bytes + kExtension, 0, kElementSize - kExtension);
        bytes[kExtension + 1] = 0xAA;
    }
    double start = !r2 ? 364 : rate == 96000 ? 340 : 270;
    NSString *summary = [NSString stringWithFormat:@"aptX Adaptive R%d HQ %g kHz/24-bit stereo, adaptive bitrate",
                         r2 ? 2 : 1, rate / 1000];
    return [[CodecConfiguration alloc] initWithCodec:self.identifier element:config sampleRate:rate bitsPerSample:24
                                         nominalKbps:start summary:summary parameters:@{@"r2": @(r2)}];
}

// Complete packets already fit in a single 2-DH5. Keep the stream across Wi-Fi band changes.
- (uint16_t)effectiveMTUForOutMTU:(uint16_t)outMTU prefer2DH5:(BOOL)prefer2DH5 { return outMTU; }

- (id<A2DPEncoder>)encoderForConfiguration:(CodecConfiguration *)configuration outMTU:(uint16_t)outMTU options:(CodecOptions *)options error:(NSString **)error {
    if (outMTU < kRTPHeaderBytes + kBBAdaptivePayload) {
        if (error) *error = [NSString stringWithFormat:@"Media MTU %u is too small for aptX Adaptive HQ", outMTU];
        return nil;
    }
    AptXAdaptiveEncoder *encoder = [[AptXAdaptiveEncoder alloc] initWithRate:(uint32_t)configuration.sampleRate
                                                                       r2:[configuration.parameters[@"r2"] boolValue] options:options];
    if (!encoder && error) *error = @"Cannot initialize aptX Adaptive";
    return encoder;
}

@end
