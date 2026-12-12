#import "StreamController.h"
#import "A2DPProtocol.h"
#import "App/Support/VolumeSync.h"
#import "ldac_a2dp.h"

static int failures;
#define CHECK(expr) do { if (!(expr)) { fprintf(stderr, "Line %d: %s failed\n", __LINE__, #expr); failures++; } } while (0)

@interface A2DPSource (Testing)
- (id)chooseCodec;
- (void)signalReceived:(NSData *)data;
- (void)sendCommand:(uint8_t)signal payload:(const uint8_t *)payload length:(size_t)length
              reply:(void (^)(uint8_t, const uint8_t *, size_t))reply;
@end

@interface OfflineSource : A2DPSource
@end
@implementation OfflineSource
- (void)write:(NSData *)data {}
- (void)start { self.statusHandler(self.waitForLink ? LinkStatusStandby : LinkStatusConnecting, 0, -1); }
- (void)stopWithReason:(NSString *)reason exitCode:(int)code {}  // test delivers the asynchronous completion
@end

static OfflineSource *Source(void) {
    return [[OfflineSource alloc] initWithDevice:(id)[NSObject new] mode:SourceModePlay rate:0 file:nil seconds:0 systemAudio:NO];
}

@interface OfflineController : StreamController
@property (nonatomic, strong) OfflineSource *latest;
@end
@implementation OfflineController
- (A2DPSource *)makeSession {
    self.latest = Source();
    return self.latest;
}
@end

static void TestStop(void) {
    OfflineController *controller = [[OfflineController alloc] initWithDevice:(id)[NSObject new] virtualDevice:YES];
    [controller start];
    OfflineSource *old = controller.latest;
    __block int completed = 0;
    [controller stopWithCompletion:^{ completed++; }];
    [controller connectNow];
    CHECK(controller.latest == old && !completed);
    old.terminationHandler(0);
    CHECK(completed == 1);
    CHECK(controller.latest != old && !controller.latest.waitForLink);

    // A subsequent stop cancels the queued start and drains both completions.
    OfflineSource *next = controller.latest;
    [controller stopWithCompletion:^{ completed++; }];
    [controller start];
    [controller stopWithCompletion:^{ completed++; }];
    next.terminationHandler(0);
    CHECK(completed == 3 && controller.latest == next && controller.status == LinkStatusStopped);
}

static void TestSignal(BOOL split) {
    OfflineSource *source = Source();
    __block int received = 0;
    uint8_t seid = 4;
    [source sendCommand:kSigOpen payload:&seid length:1 reply:^(uint8_t type, const uint8_t *p, size_t length) {
        CHECK(type == kMsgAccept && length == 0);
        received++;
    }];
    uint8_t data[] = { kMsgAccept, kSigOpen };
    if (split) {
        [source signalReceived:[NSData dataWithBytes:data length:1]];
        CHECK(received == 0);
        [source signalReceived:[NSData dataWithBytes:data + 1 length:1]];
    } else {
        [source signalReceived:[NSData dataWithBytes:data length:sizeof(data)]];
    }
    CHECK(received == 1);
}

// Two adjacent DELAY_REPORT commands with a read boundary inside the first payload.
static void TestSignalPayload(void) {
    OfflineSource *source = Source();
    uint8_t data[] = { kMsgCommand, kSigDelayReport, 4, 0x03, 0xe8, kMsgCommand, kSigDelayReport, 4, 0x07, 0xd0 };
    [source signalReceived:[NSData dataWithBytes:data length:4]];
    CHECK(source.headsetDelayMs == 0);
    [source signalReceived:[NSData dataWithBytes:data + 4 length:sizeof(data) - 4]];
    CHECK(source.headsetDelayMs == 200);
}

static id FullEndpoint(CodecID identifier) {
    id endpoint = [NSClassFromString(@"SinkEndpoint") new];
    A2DPCodec *codec = [A2DPCodec codecWithID:identifier];
    [endpoint setValue:codec forKey:@"codec"];
    [endpoint setValue:codec.fullCapabilityElement forKey:@"codecElement"];
    return endpoint;
}

static id Endpoint(uint8_t mask) {
    id endpoint = FullEndpoint(CodecIDLDAC);
    NSMutableData *element = [[endpoint valueForKey:@"codecElement"] mutableCopy];
    ((uint8_t *)element.mutableBytes)[8] = mask;
    [endpoint setValue:element forKey:@"codecElement"];
    return endpoint;
}

static void TestAdaptiveChoice(void) {
    OfflineSource *source = Source();
    id adaptive = FullEndpoint(CodecIDAptXAdaptive), hd = FullEndpoint(CodecIDAptXHD);
    id ldac = FullEndpoint(CodecIDLDAC);
    [source setValue:@[hd, adaptive, ldac] forKey:@"endpoints"];
    CHECK([[source chooseCodec] valueForKey:@"endpoint"] == ldac);
    [source setValue:@[hd, adaptive] forKey:@"endpoints"];
    CHECK([[source chooseCodec] valueForKey:@"endpoint"] == adaptive);
    source.options.preferredCodec = CodecIDAptXHD;
    CHECK([[source chooseCodec] valueForKey:@"endpoint"] == hd);
    source.options.preferredCodec = CodecIDAptXAdaptive;
    NSMutableDictionary *failed = [source valueForKey:@"failedCodecs"];
    failed[CodecIDAptXAdaptive] = @(CodecFallbackRejected);
    id choice = [source chooseCodec];
    CHECK([choice valueForKey:@"endpoint"] == hd);
    CHECK([[choice valueForKey:@"fallbackCodec"] isEqual:CodecIDAptXAdaptive]);
    CHECK([[choice valueForKey:@"fallbackReason"] integerValue] == CodecFallbackRejected);
}

static double Choose(NSArray *endpoints, double desired, double ceiling) {
    OfflineSource *source = Source();
    [source setValue:endpoints forKey:@"endpoints"];
    source.desiredSampleRate = desired;
    source.options.maxSampleRate = ceiling;
    CodecConfiguration *configuration = [[source chooseCodec] valueForKey:@"configuration"];
    return configuration.sampleRate;
}

static void TestRates(void) {
    id high = Endpoint(kLdacFreq96000), low = Endpoint(kLdacFreq48000);
    for (NSArray *endpoints in @[@[high, low], @[low, high]]) {
        CHECK(Choose(endpoints, 48000, 48000) == 48000);
        CHECK(Choose(endpoints, 96000, 0) == 96000);
    }
    [high setValue:@YES forKey:@"busy"];
    CHECK(Choose(@[high, low], 96000, 0) == 48000);
    NSArray *mixed = @[Endpoint(kLdacFreq48000 | kLdacFreq88200)];
    CHECK(Choose(mixed, A2DPHighestSampleRate, 0) == 88200);
    CHECK(Choose(mixed, 192000, 0) == 48000);
    CHECK(Choose(mixed, A2DPHighestSampleRate, 48000) == 48000);
}

static void TestMTU(void) {
    CodecOptions *options = [CodecOptions new];
    for (CodecID name in @[CodecIDAptXHD, CodecIDAAC, CodecIDSBC]) {
        A2DPCodec *codec = [A2DPCodec codecWithID:name];
        CodecConfiguration *config = [codec configurationForCapability:codec.fullCapabilityElement sampleRate:48000 options:options];
        CHECK(config != nil);
        for (NSNumber *mtu in @[@10, @11, @12]) {
            NSString *error = nil;
            CHECK(![codec encoderForConfiguration:config outMTU:mtu.unsignedShortValue options:options error:&error]);
            CHECK(error.length);
        }
        if (![name isEqual:CodecIDAptXHD]) continue;
        CHECK(![codec encoderForConfiguration:config outMTU:17 options:options error:NULL]);
        CHECK([codec encoderForConfiguration:config outMTU:18 options:options error:NULL].framesPerCall == 4);
        CHECK([codec encoderForConfiguration:config outMTU:895 options:options error:NULL].framesPerCall == 588);
    }
}

@interface VolumeSync (Testing)
- (void)localVolumeChanged;
@end

@interface OfflineVolume : VolumeSync
@property (nonatomic) float scalar;
@end
@implementation OfflineVolume
@synthesize scalar = _scalar;
- (BOOL)attach { return YES; }
- (void)setHardwareMode:(BOOL)enabled {
    [self setValue:@(enabled) forKey:@"_wantHardwareMode"];
    [self setValue:@(enabled) forKey:@"_hardwareMode"];
}
@end

static void TestVolume(void) {
    OfflineVolume *sync = [OfflineVolume new];
    __block BOOL connected = YES;
    __block int remote = -1;
    sync.sendVolumeHandler = ^BOOL(int volume) {
        if (!connected) return NO;
        remote = volume;
        return YES;
    };
    sync.scalar = 0.5f;
    [sync remoteVolumeChanged:100];
    CHECK(remote == 64 && [[sync valueForKey:@"hardwareMode"] boolValue]);
    connected = NO;
    sync.scalar = 0.1f;
    [sync localVolumeChanged];
    CHECK(remote == 64 && ![[sync valueForKey:@"hardwareMode"] boolValue]);
    [sync remoteVolumeChanged:64];
    CHECK(![[sync valueForKey:@"hardwareMode"] boolValue]);
    connected = YES;
    [sync remoteVolumeChanged:64];
    CHECK(remote == 13);
    [sync remoteVolumeChanged:-1];
    CHECK(![[sync valueForKey:@"hardwareMode"] boolValue]);
}

int main(void) {
    @autoreleasepool {
        TestStop();
        TestSignal(NO);
        TestSignal(YES);
        TestSignalPayload();
        TestRates();
        TestAdaptiveChoice();
        TestMTU();
        TestVolume();
    }
    printf("Session checks: %d failures\n", failures);
    return failures != 0;
}
