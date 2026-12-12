// Exercise the actual app-facing codec API with packed S24LE, no Bluetooth required.
#import "A2DPCodec.h"
#import "MediaStreamer.h"
#import "TestSources.h"
#include <CommonCrypto/CommonDigest.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures;
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Line %d: %s failed\n", __LINE__, #expr); failures++; } } while (0)

// R1 Px7 S2e from aptx-linux's fixtures. The sink leaves one latency field unspecified.
static NSData *R1Capability(void) {
    static const uint8_t caps[42] = {
        0, 0xFF, 0xD7, 0, 0, 0, 0xAD, 0, 0x19, 0x0A, 0x37, 0x6A, 0, 0xAF, 0x64, 0x4B, 0, 0, 0xAA
    };
    return [NSData dataWithBytes:caps length:sizeof(caps)];
}

static void TestNegotiation(void) {
    A2DPCodec *codec = [A2DPCodec codecWithID:CodecIDAptXAdaptive];
    CodecOptions *options = [CodecOptions new];
    CHECK(codec && [A2DPCodec codecForElement:R1Capability()] == codec);
    CHECK([options.priority indexOfObject:codec.identifier] < [options.priority indexOfObject:CodecIDAptXHD]);
    CHECK([[codec sampleRatesInCapability:R1Capability()] isEqual:@[@48000]]);
    CHECK(![codec configurationForCapability:R1Capability() sampleRate:44100 options:options]);
    CodecConfiguration *cfg = [codec configurationForCapability:R1Capability() sampleRate:48000 options:options];
    static const uint8_t want[42] = {
        0, 0xFF, 0xD7, 0, 0, 0, 0xAD, 0, 0x12, 0x02, 0x50, 0x6A, 0x64, 0xAF, 0x64, 0x4B, 0, 0, 0xAA
    };
    CHECK([cfg.element isEqual:[NSData dataWithBytes:want length:sizeof(want)]]);
    CHECK(![codec encoderForConfiguration:cfg outMTU:667 options:options error:NULL]);
    CHECK([codec effectiveMTUForOutMTU:895 prefer2DH5:YES] == 895);
    for (NSUInteger len = 0; len < sizeof(want); len++) {
        NSData *truncated = [R1Capability() subdataWithRange:NSMakeRange(0, len)];
        CHECK(![codec matchesElement:truncated]);
        CHECK(![codec sampleRatesInCapability:truncated].count);
        CHECK(![codec configurationForCapability:truncated sampleRate:48000 options:options]);
    }

    NSMutableData *r2 = [codec.fullCapabilityElement mutableCopy];
    uint8_t *caps = r2.mutableBytes;
    caps[8] = 0x71;
    caps[9] = 0x08;
    cfg = [codec configurationForCapability:r2 sampleRate:44100 options:options];
    static const uint8_t r2Want[42] = {
        0, 0xFF, 0xD7, 0, 0, 0, 0xAD, 0, 0x42, 0x08, 0x50, 0x64, 0x64, 0x64, 0xFF, 0xFF, 0, 1,
        0x92, 0, 0, 0x0F, 2, 3, 3, 3, 0, 0xAA, 2
    };
    CHECK([cfg.element isEqual:[NSData dataWithBytes:r2Want length:sizeof(r2Want)]]);
    caps[18] |= 0x80;
    CHECK(![codec configurationForCapability:r2 sampleRate:44100 options:options]);
    CHECK([codec configurationForCapability:r2 sampleRate:48000 options:options]);
    caps[9] = 1;
    CHECK(![codec sampleRatesInCapability:r2].count);
    CHECK(![codec configurationForCapability:r2 sampleRate:48000 options:options]);
    caps[9] = 2;
    caps[17] = 0xFF;
    CHECK(![codec sampleRatesInCapability:r2].count);
}

// Simulate reading a headphone cached by a build that only knew the vendor ID.
static void TestCachedCapability(void) {
    RemoteCodec *old = [[RemoteCodec alloc] initWithCodec:nil name:@"D7/AD" sampleRates:@[] element:R1Capability()];
    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:@[old] requiringSecureCoding:YES error:&error];
    CHECK(data && !error);
    if (!data) return;
    NSArray<RemoteCodec *> *restored = [NSKeyedUnarchiver unarchivedArrayOfObjectsOfClass:RemoteCodec.class fromData:data error:&error];
    CHECK(!error && restored.count == 1);
    CHECK([restored.firstObject.codec isEqual:CodecIDAptXAdaptive]);
    CHECK([restored.firstObject.sampleRates isEqual:@[@48000]]);
    CHECK([restored.firstObject.element isEqual:R1Capability()]);
}

static void Noise(uint8_t *pcm, size_t frames, uint32_t *seed) {
    for (size_t i = 0; i < frames * 2; i++) {
        *seed = *seed * 1664525u + 1013904223u;
        *pcm++ = *seed >> 8;
        *pcm++ = *seed >> 16;
        *pcm++ = *seed >> 24;
    }
}

// SHA-256 over the first 12 reference packets from aptx-adaptive-linux tests/vectors/parity,
// byte-swapped in 16-bit pairs for A2DP. Generate the same PCM from the published test seed.
static void TestVector(BOOL r2, double rate, uint32_t timestamp, NSString *expected) {
    A2DPCodec *codec = [A2DPCodec codecWithID:CodecIDAptXAdaptive];
    CodecOptions *options = [CodecOptions new];
    options.deviceAddress = [NSString stringWithFormat:@"vector-%d-%.0f", r2, rate];
    CodecConfiguration *cfg = [codec configurationForCapability:r2 ? codec.fullCapabilityElement : R1Capability()
                                                    sampleRate:rate options:options];
    id<A2DPEncoder> encoder = [codec encoderForConfiguration:cfg outMTU:668 options:options error:NULL];
    CHECK(encoder && encoder.framesPerCall == (size_t)rate / 1000);
    if (!encoder) return;
    if (r2 && rate == 48000) {
        [encoder tickAdaptiveBitrate:0.6 queueDepth:6];
        CHECK(encoder.bitrateKbps == 204);
    }
    uint32_t seed = 1;
    NSMutableData *pcm = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
    NSMutableData *payload = [NSMutableData data];
    uint16_t seq = 0;
    for (int i = 0; i < 380 && seq < 12; i++) {
        Noise(pcm.mutableBytes, encoder.framesPerCall, &seed);
        NSArray *packets = [encoder encode:pcm.bytes error:NULL];
        CHECK(packets && packets.count <= 1);
        for (NSData *packet in packets) {
            CHECK(packet.length == 668);
            if (packet.length != 668) return;
            const uint8_t *bytes = packet.bytes;
            CHECK(bytes[0] == 0x80 && bytes[1] == 0x60 && bytes[2] == 0 && bytes[3] == seq);
            CHECK(bytes[4] == 0 && bytes[5] == 0 && (bytes[6] << 8 | bytes[7]) == timestamp);
            CHECK(!bytes[8] && !bytes[9] && !bytes[10] && bytes[11] == 0xA3);
            [payload appendBytes:bytes + 12 length:656];
            seq++;
        }
    }
    CHECK(seq == 12);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(payload.bytes, (CC_LONG)payload.length, digest);
    NSMutableString *hash = [NSMutableString string];
    for (size_t i = 0; i < sizeof(digest); i++) [hash appendFormat:@"%02x", digest[i]];
    printf("R%d %.0f Hz: %s\n", r2 ? 2 : 1, rate, hash.UTF8String);
    CHECK([hash isEqualToString:expected]);
}

// In host mode a pending rate change must neither split the current packet nor stamp it
// with the duration of the next packet. Switch during the first packet, at sequence wrap.
static void TestAdaptiveBoundary(void) {
    A2DPCodec *codec = [A2DPCodec codecWithID:CodecIDAptXAdaptive];
    CodecOptions *options = [CodecOptions new];
    options.deviceAddress = @"boundary";
    CodecConfiguration *cfg = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:48000 options:options];
    id<A2DPEncoder> encoder = [codec encoderForConfiguration:cfg outMTU:668 options:options error:NULL];
    CHECK(encoder && encoder.framesPerCall == 48 && encoder.bitrateKbps == 270);
    if (!encoder || encoder.framesPerCall != 48) return;
    encoder.rtpSequence = UINT16_MAX;
    NSData *silence = [NSMutableData dataWithLength:encoder.framesPerCall * kPCMBytesPerSample];
    for (int ms = 1; ms <= 44; ms++) {
        if (ms == 8) [encoder tickAdaptiveBitrate:0.6 queueDepth:6];
        NSArray<NSData *> *packets = [encoder encode:silence.bytes error:NULL];
        BOOL due = ms == 19 || ms == 44;
        CHECK(packets && packets.count == (due ? 1 : 0));
        if (!due) continue;
        NSData *packet = packets.firstObject;
        CHECK(packet.length == 668);
        if (packet.length != 668) return;
        const uint8_t *bytes = packet.bytes;
        CHECK((bytes[2] << 8 | bytes[3]) == (ms == 19 ? UINT16_MAX : 0));
        CHECK((bytes[6] << 8 | bytes[7]) == (ms == 19 ? 912 : 1200));
    }
    CHECK(encoder.bitrateKbps == 204 && encoder.rtpSequence == 1);
}

// When the effective MTU changes, the concatenated aptX payload must be byte-for-byte
// identical to the same continuous PCM encoded at a constant MTU, including parity bits.
static void TestResize(CodecID identifier) {
    A2DPCodec *codec = [A2DPCodec codecWithID:identifier];
    CodecOptions *options = [CodecOptions new];
    CodecConfiguration *cfg = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:48000 options:options];
    id<A2DPEncoder> encoder = [codec encoderForConfiguration:cfg outMTU:895 options:options error:NULL];
    id<A2DPEncoder> reference = [codec encoderForConfiguration:cfg outMTU:895 options:options error:NULL];
    int fd[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, fd)) { failures++; return; }
    L2CAPSocket *socket = [[L2CAPSocket alloc] initWithFD:fd[0] outMTU:895];
    ToneSource *tone = [[ToneSource alloc] initWithRate:48000 seconds:1];
    MediaStreamer *streamer = [[MediaStreamer alloc] initWithSocket:socket rate:48000 source:tone encoder:encoder label:identifier];
    size_t header = [identifier isEqual:CodecIDAptXHD] ? 12 : 0;
    uint8_t pcm[6144];
    uint32_t seed = 1, refSeed = 1;
    NSMutableData *actual = [NSMutableData data], *expected = [NSMutableData data];
    for (int i = 0; i < 48; i++) {
        uint16_t mtu = i % 3 == 1 ? 675 : 895;
        CHECK([streamer applyOutMTU:mtu]);
        CHECK(encoder.framesPerCall == ((mtu - header) / (header ? 6 : 4)) * 4);
        CHECK([[streamer valueForKey:@"pcm"] length] == encoder.framesPerCall * kPCMBytesPerSample);
        Noise(pcm, encoder.framesPerCall, &seed);
        NSData *packet = [encoder encode:pcm error:NULL].firstObject;
        CHECK(packet.length <= mtu && packet.length > header);
        if (packet.length <= header || packet.length > mtu) break;
        [actual appendBytes:(const uint8_t *)packet.bytes + header length:packet.length - header];
        Noise(pcm, reference.framesPerCall, &refSeed);
        packet = [reference encode:pcm error:NULL].firstObject;
        CHECK(packet.length > header);
        if (packet.length <= header) break;
        [expected appendBytes:(const uint8_t *)packet.bytes + header length:packet.length - header];
    }
    CHECK(actual.length && actual.length <= expected.length && [actual isEqual:[expected subdataWithRange:NSMakeRange(0, actual.length)]]);
    size_t frames = encoder.framesPerCall;
    CHECK(![streamer applyOutMTU:1] && encoder.framesPerCall == frames);
    [socket close];
    close(fd[1]);
}

int main(void) {
    @autoreleasepool {
        TestNegotiation();
        TestCachedCapability();
        TestAdaptiveBoundary();
        TestVector(NO, 48000, 672, @"c257c08c7c1edc16e14fca2859753aef62c9db697a14c5f12dfe1f4c03d5b80e");
        TestVector(YES, 44100, 837, @"2c2b107cf75182ff21f78946ca5ac5df640584d08456934dd6dc95cc80e704ff");
        TestVector(YES, 48000, 1200, @"0db0fe055c66208272eecf941a90913ee635df591b89721022dddfabf2b8cdc4");
        TestVector(YES, 96000, 1440, @"f5722d691212bc7e0230267e6e5b1ecd089f9a9b3720b4981f46b822a7cba357");
        TestResize(CodecIDAptX);
        TestResize(CodecIDAptXHD);
    }
    printf("aptX packet tests: %d failures\n", failures);
    return failures != 0;
}
