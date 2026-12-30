/* Exercise the real controller without capture, windows, services or power
 * actions. Every IOKit assertion and pmset/spawn call below is a stub. */
#define CGDisplayHideCursor rv_test_hide_cursor
#define CGDisplayShowCursor rv_test_show_cursor
#define main rv_unused_rescue_main
#define IOPMAssertionCreateWithName rv_test_assertion_create
#define IOPMAssertionDeclareUserActivity rv_test_user_activity
#define IOPMAssertionRelease rv_test_assertion_release
#define posix_spawn rv_test_spawn
#define waitpid rv_test_waitpid
#include "../main.m"
#undef main
#include <assert.h>
#include <stdatomic.h>

static unsigned assertionCreates, assertionReleases, wakes;
static IOReturn activityResult = kIOReturnSuccess;
static IOReturn assertionResult = kIOReturnSuccess;
static IOPMAssertionID lastActivityInput;
CGError rv_test_hide_cursor(CGDirectDisplayID display) { (void)display; return kCGErrorSuccess; }
CGError rv_test_show_cursor(CGDirectDisplayID display) { (void)display; return kCGErrorSuccess; }
static atomic_int spawnResult, waitDelayMs, spawnCalls;
IOReturn rv_test_assertion_create(CFStringRef type, IOPMAssertionLevel level,
    CFStringRef name, IOPMAssertionID *id) {
    (void)type; (void)level; (void)name;
    if (assertionResult != kIOReturnSuccess) return assertionResult;
    *id = ++assertionCreates;
    return kIOReturnSuccess;
}
IOReturn rv_test_user_activity(CFStringRef name, IOPMUserActiveType type, IOPMAssertionID *id) {
    (void)name; (void)type; lastActivityInput = *id; wakes++;
    if (activityResult == kIOReturnSuccess) *id = 1000 + wakes;
    return activityResult;
}
IOReturn rv_test_assertion_release(IOPMAssertionID id) { (void)id; assertionReleases++; return kIOReturnSuccess; }
int rv_test_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
    const posix_spawnattr_t *attrs, char *const argv[], char *const envp[]) {
    (void)actions; (void)attrs; (void)envp;
    assert(strcmp(path, "/usr/bin/pmset") == 0 && strcmp(argv[1], "displaysleepnow") == 0);
    atomic_fetch_add(&spawnCalls, 1);
    *pid = 123;
    return atomic_load(&spawnResult);
}
pid_t rv_test_waitpid(pid_t pid, int *status, int options) {
    (void)options;
    usleep((useconds_t)atomic_load(&waitDelayMs) * 1000);
    *status = 0;
    return pid;
}

@interface TestAudioPreview : NSObject
@property(nonatomic) float volume;
@end
@implementation TestAudioPreview
@end

@interface TestCaptureSession : NSObject
@property(nonatomic, copy) NSArray *outputs;
@property(nonatomic, strong) dispatch_semaphore_t stopGate;
@property(atomic) BOOL stopped;
@property(atomic) BOOL stoppedOnMainThread;
@property(nonatomic, getter=isRunning) BOOL running;
@end
@implementation TestCaptureSession
- (void)stopRunning {
    self.stoppedOnMainThread = NSThread.isMainThread;
    dispatch_semaphore_wait(self.stopGate, DISPATCH_TIME_FOREVER);
    self.stopped = YES;
    self.running = NO;
}
@end

@interface TestRescueController : RescueController
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *replies;
@property(nonatomic) BOOL presentedFullscreen;
@property(nonatomic) BOOL panelIsAsleep;
@property(nonatomic) double panelLevel;
@property(nonatomic, strong) NSNumber *savedLevel;
@property(nonatomic) unsigned brightnessWrites;
@end
@implementation TestRescueController
- (AVCaptureDevice *)findDevice:(NSString *)mediaType filter:(NSString *)filter currentID:(NSString *)currentID {
    (void)mediaType; (void)filter; (void)currentID; return nil; // Never enumerate physical devices.
}
- (void)presentHDMIFullscreen:(BOOL)fullscreen { self.presentedFullscreen = self.hdmiFullscreen = fullscreen; }
- (NSNumber *)receiverBrightness { return self.savedLevel; }
- (BOOL)readLitPanel:(CGDirectDisplayID)display brightness:(double *)current {
    (void)display;
    *current = self.panelLevel;
    return !self.panelIsAsleep;
}
- (BOOL)restorePanel:(CGDirectDisplayID)display brightness:(double)target {
    (void)display;
    self.brightnessWrites++;
    self.panelLevel = target;
    return YES;
}
- (void)replyToPowerRequest:(NSString *)requestID displayOn:(BOOL)on accepted:(BOOL)accepted {
    if (!requestID) return;
    [self.replies addObject:@{@"requestID":requestID, @"displayOn":@(on), @"accepted":@(accepted)}];
}
@end
static void request(TestRescueController *c, NSString *id, BOOL on, uint64_t issued) {
    NSNotification *n = [NSNotification notificationWithName:@RV_POWER_REQUEST_NOTIFICATION object:nil
        userInfo:@{@"requestID":id, @"displayOn":@(on), @"issuedMs":@(issued)}];
    [c displayPowerRequested:n];
}

@interface TestDiscoveryController : TestRescueController
@property(nonatomic, strong) dispatch_semaphore_t discoveryGate;
@property(atomic) unsigned videoDiscoveries;
@property(nonatomic) unsigned graphStarts;
@end
@implementation TestDiscoveryController
- (AVCaptureDevice *)findDevice:(NSString *)mediaType filter:(NSString *)filter currentID:(NSString *)currentID {
    (void)filter; (void)currentID;
    if ([mediaType isEqualToString:AVMediaTypeVideo]) {
        self.videoDiscoveries += 1;
        dispatch_semaphore_wait(self.discoveryGate, DISPATCH_TIME_FOREVER);
    }
    return nil;
}
- (void)startCaptureVideo:(AVCaptureDevice *)video audio:(AVCaptureDevice *)audio began:(uint64_t)began {
    (void)video; (void)audio; (void)began; self.graphStarts += 1;
}
@end
static void finish(TestRescueController *c) {
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 2;
    while (c.displaySleepPending && CFAbsoluteTimeGetCurrent() < deadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(!c.displaySleepPending);
}

static void testPackedHDMI(void) {
    const OSType formats[] = { kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs,
                               kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB };
    const uint8_t patterns[][4] = { {128,16,128,16}, {16,128,16,128}, {0,0,0,255}, {255,0,0,0} };
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); ++i) {
        CVPixelBufferRef pixels = NULL;
        assert(CVPixelBufferCreate(NULL, 322, 180, formats[i], NULL, &pixels) == kCVReturnSuccess);
        assert(CVPixelBufferLockBaseAddress(pixels, 0) == kCVReturnSuccess);
        size_t stride = CVPixelBufferGetBytesPerRow(pixels);
        uint8_t *bytes = CVPixelBufferGetBaseAddress(pixels);
        for (size_t y = 0; y < 180; ++y)
            for (size_t x = 0; x < 322 * (i < 2 ? 2 : 4); x += 4)
                memcpy(bytes + y * stride + x, patterns[i], 4);
        CVPixelBufferUnlockBaseAddress(pixels, 0);
        assert(RVIsBlackHDMIFrame(pixels) == (formats[i] != kCVPixelFormatType_32ARGB));
        assert(CVPixelBufferLockBaseAddress(pixels, 0) == kCVReturnSuccess);
        bytes = CVPixelBufferGetBaseAddress(pixels);
        memset(bytes + 80 * stride, 235, 64);
        CVPixelBufferUnlockBaseAddress(pixels, 0);
        assert(!RVIsBlackHDMIFrame(pixels));
        CVPixelBufferRelease(pixels);
    }
}

/* Use the real AVFoundation delegate with a synthetic UVC buffer. No device
 * or window is opened, including for the network-free wake path. */
static void deliverNV12(TestRescueController *controller, uint8_t y, uint8_t chroma) {
    CVPixelBufferRef pixels = NULL;
    assert(CVPixelBufferCreate(NULL, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                               NULL, &pixels) == kCVReturnSuccess);
    assert(CVPixelBufferLockBaseAddress(pixels, 0) == kCVReturnSuccess);
    for (size_t plane = 0; plane < 2; ++plane)
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels, plane), plane ? chroma : y,
               CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane));
    CVPixelBufferUnlockBaseAddress(pixels, 0);
    CMVideoFormatDescriptionRef format = NULL;
    assert(CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixels, &format) == noErr);
    CMSampleBufferRef sample = NULL;
    CMSampleTimingInfo timing = { CMTimeMake(1, 60), kCMTimeZero, kCMTimeInvalid };
    assert(CMSampleBufferCreateReadyWithImageBuffer(NULL, pixels, format, &timing, &sample) == noErr);
    uint64_t count = controller.hdmiFrameCount;
    [controller captureOutput:controller.session.outputs.firstObject didOutputSampleBuffer:sample
               fromConnection:(AVCaptureConnection *)[NSObject new]];
    CFRelease(sample);
    CFRelease(format);
    CVPixelBufferRelease(pixels);
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 1;
    while (controller.hdmiFrameCount == count && CFAbsoluteTimeGetCurrent() < deadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(controller.hdmiFrameCount == count + 1);
}

static void sampleBrightnessTwice(TestRescueController *c) {
    c.brightnessNextCheckMs = 0;
    [c maintainDisplayBrightness];
    c.brightnessNextCheckMs = 1;
    [c maintainDisplayBrightness];
}

static void testHDMIBrightness(void) {
    TestRescueController *c = [TestRescueController new];
    struct rv_display_signal_state state;
    rv_display_signal_init(&state);
    rv_display_signal_note_hdmi_frame(&state, RVMonotonicMilliseconds());
    c.signalState = state;
    c.savedLevel = @0.816;
    c.panelLevel = 0.18;
    [c updateVideoPresentation:YES];
    sampleBrightnessTwice(c);
    assert(c.brightnessWrites == 1 && c.panelLevel == 0.816); // HDMI-only launch
    c.savedLevel = @0.30;
    c.panelLevel = 0.30;
    sampleBrightnessTwice(c);
    assert(c.brightnessWrites == 1 && c.brightnessBaseline == 0.30);
    c.panelLevel = 0.12;
    c.panelIsAsleep = YES;
    sampleBrightnessTwice(c);
    c.panelIsAsleep = NO;
    c.displaySleepPending = YES;
    sampleBrightnessTwice(c);
    c.displaySleepPending = NO;
    c.hostSystemSleeping = YES;
    sampleBrightnessTwice(c);
    c.hostSystemSleeping = NO;
    assert(c.brightnessWrites == 1);
    sampleBrightnessTwice(c);
    assert(c.brightnessWrites == 2 && c.panelLevel == 0.30);
    c.savedLevel = @0;
    c.panelLevel = 0;
    sampleBrightnessTwice(c);
    assert(!c.panelLevel && c.brightnessWrites == 2);
}

static void testOnlyDisplayHandoff(void) {
    TestRescueController *c = [TestRescueController new];
    TestCaptureSession *session = [TestCaptureSession new];
    session.outputs = @[[NSObject new]];
    c.session = (AVCaptureSession *)session;
    TestAudioPreview *audio = [TestAudioPreview new];
    c.audioPreview = (AVCaptureAudioPreviewOutput *)audio;
    struct rv_display_signal_state state;
    rv_display_signal_init(&state);
    c.signalState = state;
    [c keepSystemResponsive];
    IOPMAssertionID hostHold = c.systemAssertion;
    deliverNV12(c, 16, 128); /* A black desktop alone is a valid HDMI input. */
    assert(c.presentedFullscreen && c.holdingDisplayAwake && audio.volume == 1);
    uint64_t now = RVMonotonicMilliseconds();
    state = c.signalState;
    state.hdmi_recovery_started_ms = now - 3000;
    c.signalState = state;
    [c networkSignalChanged:[NSNotification notificationWithName:RVNetworkActiveNotification object:nil
        userInfo:@{@"frameMs":@(now), @"senderConnected":@YES, @"connectionUpdatedMs":@(now)}]];
    assert(!c.presentedFullscreen && !audio.volume);
    c.panelLevel = 0.816;
    [c maintainDisplayBrightness];
    assert(c.brightnessBaseline == 0.816);
    [c displayPowerRequested:[NSNotification notificationWithName:@RV_POWER_REQUEST_NOTIFICATION object:nil
        userInfo:@{@"requestID":@"sleep-tail", @"issuedMs":@(now), @"displayOn":@NO,
                   @"senderSleeping":@YES, @"manualOff":@NO}]];
    [c networkSignalChanged:[NSNotification notificationWithName:RVNetworkActiveNotification object:nil
        userInfo:@{@"senderConnected":@YES, @"connectionUpdatedMs":@(now - 1),
                   @"senderSleeping":@NO, @"manualOff":@NO}]];
    assert(c.signalState.sender_sleeping); /* Queued state from before the power command. */
    [c networkSignalChanged:[NSNotification notificationWithName:RVNetworkInactiveNotification object:nil
        userInfo:@{@"senderConnected":@NO, @"connectionUpdatedMs":@(now),
                   @"senderSleeping":@YES, @"manualOff":@NO}]];
    assert(!audio.volume); /* Socket closed before the last UVC frame expired. */
    c.panelLevel = 0.22;
    sampleBrightnessTwice(c);
    assert(!c.brightnessWrites);
    state = c.signalState;
    state.hdmi_frame_ms = now - RV_HDMI_FRAME_TIMEOUT_MS - 1;
    c.signalState = state;
    deliverNV12(c, 16, 128);
    deliverNV12(c, 17, 129);
    [c updateVideoPresentation:YES];
    assert(c.lastPowerMode == RV_POWER_SENDER_SLEEP && c.cursorHidden && !audio.volume);
    [c reconcileSenderSleep];
    finish(c);
    assert(c.displaySleeping && !c.displayAssertion && hostHold && c.systemAssertion == hostHold);
    [c screenPowerChanged:[NSNotification notificationWithName:NSWorkspaceScreensDidSleepNotification object:nil]];
    sampleBrightnessTwice(c);
    assert(!c.brightnessWrites && c.brightnessBaseline == 0.816);
    assert(c.session == (AVCaptureSession *)session && !session.stopped);
    deliverNV12(c, 16, 160); /* Dark colour is not the card's neutral black. */
    assert(c.signalState.hdmi_frame_ms >= now && !c.holdingDisplayAwake && !audio.volume);
    state = c.signalState;
    state.hdmi_recovery_started_ms = RVMonotonicMilliseconds() - RV_HDMI_RECOVERY_MS;
    c.signalState = state;
    deliverNV12(c, 80, 128); /* No TCP or keyboard required to recover. */
    assert(c.holdingDisplayAwake && c.presentedFullscreen && !c.displaySleeping);
    c.senderSleepBeganMs = RVMonotonicMilliseconds() - RV_HDMI_RECOVERY_MS - 1;
    deliverNV12(c, 80, 128);
    [c updateVideoPresentation:YES];
    sampleBrightnessTwice(c); /* No network wake packet; only fresh HDMI frames. */
    assert(c.signalState.sender_sleeping && c.brightnessWrites == 1 && c.panelLevel == 0.816);
    c.panelIsAsleep = YES; /* The OS accepted a wake but left the only panel dark. */
    unsigned previousWakes = wakes;
    c.lastPanelWakeCheckMs = 0;
    [c reconcileSenderSleep];
    [c reconcileSenderSleep];
    assert(wakes == previousWakes + 1 && c.systemAssertion == hostHold);
    c.panelIsAsleep = NO;
    [c networkSignalChanged:[NSNotification notificationWithName:RVNetworkInactiveNotification object:nil
        userInfo:@{@"senderSleeping":@NO, @"manualOff":@NO}]];
    assert(audio.volume == 1);
    request(c, @"manual-with-hdmi", NO, RVMonotonicMilliseconds());
    finish(c);
    assert(c.cursorHidden && !audio.volume && !c.presentedFullscreen && c.systemAssertion == hostHold);
    c.panelLevel = 0.1;
    sampleBrightnessTwice(c);
    assert(c.brightnessWrites == 1);
}

int main(void) { @autoreleasepool {
    assert([RVPowerNumber(@" displaysleep 10\n sleep 1\n", @"sleep") isEqual:@1]);
    assert(RVPowerNumber(@" sleep unsafe\n", @"sleep") == nil);
    NSDictionary *saved = @{@"sleep":@1, @"disablesleep":@0};
    assert([RVReceiverPowerRestoreCommand(saved, @{@"sleep":@0, @"disablesleep":@1})
        isEqualToString:@"/usr/bin/pmset -c sleep 1 && /usr/bin/pmset -a disablesleep 0"]);
    assert([RVReceiverPowerRestoreCommand(saved, @{@"sleep":@12, @"disablesleep":@0}) isEqualToString:@""]);
    assert(RVReceiverPowerRestoreCommand(@{@"sleep":@"bad", @"disablesleep":@0}, saved) == nil);
    TestRescueController *c = [TestRescueController new];
    c.replies = [NSMutableArray new];
    struct rv_display_signal_state state;
    rv_display_signal_init(&state); c.signalState = state;
    [c updateVideoPresentation:NO];
    assert(c.holdingDisplayAwake && assertionCreates == 1 && wakes == 1);
    request(c, @"future", NO, RVMonotonicMilliseconds() + 10000);
    request(c, @"expired", NO, RVMonotonicMilliseconds() - 6000);
    assert(c.replies.count == 0 && !c.signalState.manual_off);

    request(c, @"off", NO, RVMonotonicMilliseconds()); finish(c);
    assert(c.signalState.manual_off && c.displaySleeping && !c.holdingDisplayAwake);
    assert(assertionReleases == 2 && c.userActivityAssertion == kIOPMNullAssertionID &&
           [c.replies.lastObject[@"accepted"] boolValue]);
    request(c, @"wake", YES, RVMonotonicMilliseconds());
    assert(!c.signalState.manual_off && !c.displaySleeping && c.holdingDisplayAwake);
    assert([c.replies.lastObject[@"accepted"] boolValue]);

    atomic_store(&spawnResult, EIO);
    request(c, @"failed", NO, RVMonotonicMilliseconds()); finish(c);
    assert(!c.signalState.manual_off && c.holdingDisplayAwake);
    assert(![c.replies.lastObject[@"accepted"] boolValue]);
    atomic_store(&spawnResult, 0);

    request(c, @"stale-off", NO, RVMonotonicMilliseconds());
    request(c, @"new-wake", YES, RVMonotonicMilliseconds()); finish(c);
    assert(!c.signalState.manual_off && c.holdingDisplayAwake && !c.displaySleeping);
    assert(![c.replies.lastObject[@"accepted"] boolValue]);

    request(c, @"restart-off", NO, RVMonotonicMilliseconds());
    [c receiverRestarted:nil]; finish(c);
    assert(!c.signalState.manual_off && c.signalState.rescue_locked && c.holdingDisplayAwake);
    assert(![c.replies.lastObject[@"accepted"] boolValue]);

    atomic_store(&waitDelayMs, 200);
    request(c, @"late-off", NO, RVMonotonicMilliseconds() - 4900); finish(c);
    assert(!c.signalState.manual_off && c.holdingDisplayAwake && !c.displaySleeping);
    assert(![c.replies.lastObject[@"accepted"] boolValue]);
    TestAudioPreview *audio = [TestAudioPreview new];
    c.audioPreview = (AVCaptureAudioPreviewOutput *)audio;
    state = c.signalState;
    rv_display_signal_note_hdmi_frame(&state, RVMonotonicMilliseconds());
    c.signalState = state;
    [c updateVideoPresentation:YES];
    assert(c.presentedFullscreen);
    c.fullscreenDismissed = YES;
    [c updateVideoPresentation:YES];
    assert(!c.presentedFullscreen && !c.cursorHidden);
    [c showHDMIFullscreen:nil];
    assert(c.presentedFullscreen);
    NSNotification *recovering = [NSNotification notificationWithName:RVNetworkRecoveringNotification object:nil
        userInfo:@{@"frameMs":@(RVMonotonicMilliseconds())}];
    [c networkSignalChanged:recovering];
    assert(c.signalState.rescue_locked && !c.networkVisible && audio.volume == 1.0f);
    NSNotification *active = [NSNotification notificationWithName:RVNetworkActiveNotification object:nil
        userInfo:@{@"frameMs":@(RVMonotonicMilliseconds())}];
    [c networkSignalChanged:active];
    assert(c.networkVisible && audio.volume == 0.0f && !c.presentedFullscreen);
    [c networkSignalChanged:[NSNotification notificationWithName:RVNetworkInactiveNotification object:nil]];
    assert(!c.networkVisible && c.signalState.rescue_locked && audio.volume == 1.0f && c.presentedFullscreen);
    unsigned before = wakes;
    IOPMAssertionID previousActivity = c.userActivityAssertion;
    request(c, @"wake-already-awake", YES, RVMonotonicMilliseconds());
    assert(wakes == before + 1); /* Explicit wake is not inferred from our cached intent. */
    assert(previousActivity != kIOPMNullAssertionID && lastActivityInput == previousActivity);
    state = c.signalState;
    state.rescue_locked = 0; state.network_active = 1;
    state.network_updated_ms = state.network_frame_ms = RVMonotonicMilliseconds();
    c.signalState = state;
    [c updateVideoPresentation:NO];
    assert(c.lastPowerMode == RV_POWER_NORMAL);
    before = wakes;
    [c networkSignalChanged:[NSNotification notificationWithName:RVNetworkInactiveNotification object:nil]];
    assert(c.lastPowerMode == RV_POWER_RESCUE_LOCK && wakes == before + 1);
    NSNotification *manual = [NSNotification notificationWithName:RVNetworkInactiveNotification object:nil
        userInfo:@{@"manualRescue":@YES, @"debugVisible":@YES, @"debugLine1":@"diagnostics"}];
    [c networkSignalChanged:manual];
    [c updateVideoPresentation:NO];
    assert(c.manualRescue && c.presentedFullscreen); /* R works even without HDMI frames. */
    [c networkSignalChanged:active];
    assert(!c.manualRescue && !c.presentedFullscreen);
    [c networkSignalChanged:manual];
    [c receiverRestarted:nil];
    assert(!c.manualRescue);

    /* A display hold is not proof that user activity successfully woke it.
     * Failed wakes must receive a negative ACK and be retried without input. */
    activityResult = kIOReturnError;
    before = wakes;
    request(c, @"failed-wake", YES, RVMonotonicMilliseconds());
    assert(wakes == before + 1 && !c.holdingDisplayAwake);
    assert(![c.replies.lastObject[@"accepted"] boolValue]);
    [c updateVideoPresentation:NO];
    assert(wakes == before + 2 && !c.holdingDisplayAwake);
    activityResult = kIOReturnSuccess;
    [c updateVideoPresentation:NO];
    assert(wakes == before + 3 && c.holdingDisplayAwake);

    request(c, @"off-before-hold-failure", NO, RVMonotonicMilliseconds()); finish(c);
    assertionResult = kIOReturnError;
    request(c, @"failed-display-hold", YES, RVMonotonicMilliseconds());
    assert(!c.holdingDisplayAwake && ![c.replies.lastObject[@"accepted"] boolValue]);
    assertionResult = kIOReturnSuccess;
    [c updateVideoPresentation:NO];
    assert(c.holdingDisplayAwake);

    /* OS notifications can arrive after pmset completion and its wake ACK. */
    before = wakes;
    [c screenPowerChanged:[NSNotification notificationWithName:NSWorkspaceScreensDidSleepNotification object:nil]];
    assert(wakes == before + 1 && c.holdingDisplayAwake && !c.displaySleeping);
    activityResult = kIOReturnError;
    [c screenPowerChanged:[NSNotification notificationWithName:NSWorkspaceScreensDidSleepNotification object:nil]];
    assert(!c.holdingDisplayAwake && c.displaySleeping);
    activityResult = kIOReturnSuccess;
    [c updateVideoPresentation:NO];
    assert(c.holdingDisplayAwake && !c.displaySleeping);
    request(c, @"manual-off-during-notifications", NO, RVMonotonicMilliseconds()); finish(c);
    before = wakes;
    for (NSString *name in @[NSWorkspaceScreensDidSleepNotification, NSWorkspaceScreensDidWakeNotification,
                             NSWorkspaceDidWakeNotification]) {
        [c screenPowerChanged:[NSNotification notificationWithName:name object:nil]];
        assert(c.signalState.manual_off && !c.holdingDisplayAwake && wakes == before);
    }

    /* A failed host hold is retried independently from display power. */
    TestRescueController *host = [TestRescueController new];
    assertionResult = kIOReturnError;
    [host keepSystemResponsive];
    assert(host.systemAssertion == kIOPMNullAssertionID);
    assertionResult = kIOReturnSuccess;
    [host keepSystemResponsive];
    assert(host.systemAssertion != kIOPMNullAssertionID);
    TestRescueController *sleeper = [TestRescueController new];
    rv_display_signal_init(&state); sleeper.signalState = state;
    [sleeper updateVideoPresentation:NO];
    before = wakes;
    [sleeper hostSystemWillSleep:nil];
    [sleeper screenPowerChanged:[NSNotification notificationWithName:NSWorkspaceScreensDidSleepNotification object:nil]];
    [sleeper updateVideoPresentation:YES];
    assert(sleeper.hostSystemSleeping && !sleeper.holdingDisplayAwake && wakes == before);
    [sleeper screenPowerChanged:[NSNotification notificationWithName:NSWorkspaceDidWakeNotification object:nil]];
    assert(!sleeper.hostSystemSleeping && sleeper.holdingDisplayAwake && wakes == before + 1);
    unsigned creates = assertionCreates;
    [host keepSystemResponsive];
    assert(assertionCreates == creates);
    /* A stuck UVC close must not delay a Sender sleep/wake ACK or allow a
     * second capture graph to open while the previous one is closing. */
    TestRescueController *busy = [TestRescueController new];
    busy.replies = [NSMutableArray new];
    rv_display_signal_init(&state); busy.signalState = state;
    TestCaptureSession *capture = [TestCaptureSession new];
    capture.stopGate = dispatch_semaphore_create(0);
    busy.session = (AVCaptureSession *)capture;
    TestCaptureSession *blockedAudio = [TestCaptureSession new];
    blockedAudio.stopGate = dispatch_semaphore_create(0);
    busy.audioSession = (AVCaptureSession *)blockedAudio;
    busy.captureStartPending = YES;
    [busy stopCaptureSession];
    assert(!busy.session && !busy.captureStartPending && busy.captureStopPending);
    [busy findAndStartCapture]; /* Returns before accessing actual devices. */
    request(busy, @"off-with-blocked-capture", NO, RVMonotonicMilliseconds()); finish(busy);
    assert([busy.replies.lastObject[@"accepted"] boolValue] && !capture.stopped);
    request(busy, @"wake-with-blocked-capture", YES, RVMonotonicMilliseconds());
    assert([busy.replies.lastObject[@"accepted"] boolValue] && busy.holdingDisplayAwake);
    dispatch_semaphore_signal(capture.stopGate);
    CFAbsoluteTime captureDeadline = CFAbsoluteTimeGetCurrent() + 2;
    while (busy.captureStopPending && CFAbsoluteTimeGetCurrent() < captureDeadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(!busy.captureStopPending && capture.stopped && !capture.stoppedOnMainThread);
    assert(!blockedAudio.stopped); // UAC shutdown cannot hold the UVC queue.
    dispatch_semaphore_signal(blockedAudio.stopGate);
    captureDeadline = CFAbsoluteTimeGetCurrent() + 2;
    while (!blockedAudio.stopped && CFAbsoluteTimeGetCurrent() < captureDeadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(blockedAudio.stopped && !blockedAudio.stoppedOnMainThread);
    /* Negotiation exceeding the old five-second watchdog keeps the same graph. */
    TestRescueController *negotiating = [TestRescueController new];
    TestCaptureSession *waiting = [TestCaptureSession new];
    waiting.running = YES;
    waiting.stopGate = dispatch_semaphore_create(1);
    negotiating.capturePermissionsReady = YES;
    negotiating.session = (AVCaptureSession *)waiting;
    negotiating.lastCaptureStart = CFAbsoluteTimeGetCurrent() - 10;
    [negotiating findAndStartCapture];
    assert(negotiating.session == (id)waiting && !negotiating.captureStopPending);
    negotiating.lastCaptureStart -= 30;
    [negotiating findAndStartCapture];
    assert(!negotiating.session && negotiating.captureStopPending);
    captureDeadline = CFAbsoluteTimeGetCurrent() + 2;
    while (negotiating.captureStopPending && CFAbsoluteTimeGetCurrent() < captureDeadline)
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    struct rv_capture_recovery retryState = negotiating.captureRecovery;
    assert(!negotiating.captureStopPending && waiting.stopped && rv_capture_retry_delay(&retryState) == 60);
    dispatch_semaphore_signal(waiting.stopGate); // Balance the fixture's initial permit.
    /* Sender sleep is conditional on HDMI availability; manual off remains
     * independent, including when the Sender wakes. */
    TestRescueController *automatic = [TestRescueController new];
    automatic.replies = [NSMutableArray new];
    rv_display_signal_init(&state);
    automatic.signalState = state;
    automatic.capturePermissionPending = YES;
    automatic.manualRescue = YES;
    [automatic updateVideoPresentation:NO];
    assert(!automatic.presentedFullscreen);
    [automatic findAndStartCapture];
    assert(!automatic.session); /* Authorization in progress cannot start capture. */
    automatic.capturePermissionPending = automatic.manualRescue = NO;
    uint64_t hdmiNow = RVMonotonicMilliseconds();
    rv_display_signal_note_hdmi_frame(&state, hdmiNow - 2500);
    rv_display_signal_note_hdmi_frame(&state, hdmiNow - 1500);
    rv_display_signal_note_hdmi_frame(&state, hdmiNow);
    automatic.signalState = state;
    NSDictionary *sleepInfo = @{@"requestID":@"sender-sleep", @"displayOn":@NO,
        @"issuedMs":@(RVMonotonicMilliseconds()), @"senderSleeping":@YES, @"manualOff":@NO};
    [automatic displayPowerRequested:[NSNotification notificationWithName:@RV_POWER_REQUEST_NOTIFICATION
        object:nil userInfo:sleepInfo]];
    assert(automatic.holdingDisplayAwake && !automatic.displaySleepPending && automatic.signalState.sender_sleeping);
    assert([automatic.replies.lastObject[@"accepted"] boolValue]);
    before = wakes;
    state = automatic.signalState; state.hdmi_frame_ms = 0; automatic.signalState = state;
    [automatic updateVideoPresentation:NO]; [automatic reconcileSenderSleep]; finish(automatic);
    assert(automatic.displaySleeping && !automatic.holdingDisplayAwake && automatic.signalState.sender_sleeping);
    assert(automatic.cursorHidden);
    int attempts = atomic_load(&spawnCalls);
    [automatic reconcileSenderSleep];
    assert(!automatic.displaySleepPending); /* Give the panel time to settle. */
    automatic.lastAutomaticSleepAttemptMs = 0;
    automatic.panelIsAsleep = YES;
    [automatic reconcileSenderSleep];
    assert(!automatic.displaySleepPending && atomic_load(&spawnCalls) == attempts);
    /* The panel lit up without a workspace notification after pmset succeeded. */
    automatic.panelIsAsleep = NO;
    [automatic reconcileSenderSleep]; finish(automatic);
    assert(atomic_load(&spawnCalls) == attempts + 1 && wakes == before);
    state = automatic.signalState;
    hdmiNow = RVMonotonicMilliseconds();
    rv_display_signal_note_hdmi_frame(&state, hdmiNow - 2500);
    rv_display_signal_note_hdmi_frame(&state, hdmiNow - 1500);
    rv_display_signal_note_hdmi_frame(&state, hdmiNow); automatic.signalState = state;
    [automatic updateVideoPresentation:YES];
    assert(automatic.holdingDisplayAwake && !automatic.displaySleeping && automatic.signalState.sender_sleeping);
    [automatic reconcileSenderSleep];
    assert(!automatic.displaySleepPending); /* Sustained HDMI overrides the retry. */
    request(automatic, @"manual-off-with-hdmi", NO, RVMonotonicMilliseconds()); finish(automatic);
    assert(!automatic.holdingDisplayAwake && automatic.signalState.manual_off);
    NSDictionary *wakeInfo = @{@"requestID":@"sender-wake-manual-off", @"displayOn":@NO,
        @"issuedMs":@(RVMonotonicMilliseconds()), @"senderSleeping":@NO, @"manualOff":@YES};
    [automatic displayPowerRequested:[NSNotification notificationWithName:@RV_POWER_REQUEST_NOTIFICATION
        object:nil userInfo:wakeInfo]]; finish(automatic);
    assert(automatic.signalState.manual_off && !automatic.signalState.sender_sleeping && !automatic.holdingDisplayAwake);
    /* No HDMI at sleep time: a failed first attempt must not lose the intent. */
    TestRescueController *parked = [TestRescueController new];
    parked.replies = [NSMutableArray new];
    rv_display_signal_init(&state); parked.signalState = state;
    [parked updateVideoPresentation:NO];
    atomic_store(&waitDelayMs, 0);
    atomic_store(&spawnResult, EIO);
    [parked displayPowerRequested:[NSNotification notificationWithName:@RV_POWER_REQUEST_NOTIFICATION
        object:nil userInfo:sleepInfo]];
    finish(parked);
    assert(parked.replies.count == 1 && [parked.replies.lastObject[@"accepted"] boolValue]);
    assert(parked.signalState.sender_sleeping && !parked.holdingDisplayAwake && parked.cursorHidden);
    [parked reconcileSenderSleep];
    assert(!parked.displaySleepPending);
    parked.lastAutomaticSleepAttemptMs = 0;
    atomic_store(&spawnResult, 0);
    [parked reconcileSenderSleep]; finish(parked);
    assert(parked.displaySleeping && parked.replies.count == 1);
    [parked networkSignalChanged:[NSNotification notificationWithName:RVNetworkInactiveNotification object:nil
        userInfo:@{@"senderSleeping":@NO, @"manualOff":@NO}]];
    [parked reconcileSenderSleep];
    assert(!parked.cursorHidden && parked.holdingDisplayAwake && !parked.displaySleepPending);
    TestDiscoveryController *discovery = [TestDiscoveryController new];
    discovery.discoveryGate = dispatch_semaphore_create(0);
    discovery.capturePermissionsReady = YES;
    [discovery findAndStartCapture];
    assert(discovery.captureDiscoveryPending); // Main thread remains responsive while DAL waits.
    [discovery findAndStartCapture];
    [discovery stopCaptureSession]; // A stale discovery must not reopen a stopped graph.
    dispatch_semaphore_signal(discovery.discoveryGate);
    dispatch_sync(discovery.captureQueue, ^{});
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(discovery.videoDiscoveries == 1 && discovery.graphStarts == 0);
    [discovery findAndStartCapture];
    dispatch_semaphore_signal(discovery.discoveryGate);
    dispatch_sync(discovery.captureQueue, ^{});
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    assert(discovery.videoDiscoveries == 2 && discovery.graphStarts == 1);
    TestRescueController *idle = [TestRescueController new];
    rv_display_signal_init(&state);
    uint64_t idleNow = RVMonotonicMilliseconds();
    rv_display_power_set_idle_timeout(&state, 1000, idleNow - 2000);
    idle.signalState = state;
    [idle updateVideoPresentation:NO];
    assert(idle.lastPowerMode == RV_POWER_IDLE_SLEEP && !idle.holdingDisplayAwake);
    atomic_store(&waitDelayMs, 100);
    [idle reconcileSenderSleep];
    assert(idle.displaySleepPending);
    state = idle.signalState;
    uint64_t connectionNow = RVMonotonicMilliseconds();
    rv_display_signal_set_connection(&state, 1, connectionNow, connectionNow);
    idle.signalState = state;
    [idle updateVideoPresentation:NO];
    assert(idle.holdingDisplayAwake);
    finish(idle); /* Late pmset completion must wake again after source recovery. */
    assert(idle.holdingDisplayAwake && !idle.displaySleeping && !idle.signalState.manual_off);
    state = idle.signalState;
    rv_display_signal_init(&state);
    rv_display_power_set_idle_timeout(&state, 1000, idleNow - 2000);
    idle.signalState = state;
    idle.setupVisible = YES;
    [idle updateVideoPresentation:NO];
    assert(idle.holdingDisplayAwake && idle.lastPowerMode != RV_POWER_IDLE_SLEEP);
    idle.setupVisible = NO;
    idle.hostSystemSleeping = YES;
    before = wakes;
    [idle networkSignalChanged:[NSNotification notificationWithName:RVNetworkInactiveNotification object:nil
        userInfo:@{@"senderConnected":@YES, @"connectionUpdatedMs":@(RVMonotonicMilliseconds())}]];
    assert(wakes == before && !idle.holdingDisplayAwake);
    atomic_store(&waitDelayMs, 0);
    idle.hostSystemSleeping = NO;
    rv_display_signal_init(&state);
    rv_display_power_set_idle_timeout(&state, 1000, RVMonotonicMilliseconds() - 2000);
    idle.signalState = state;
    idle.lastAutomaticSleepAttemptMs = 0;
    atomic_store(&spawnResult, EIO);
    [idle updateVideoPresentation:NO];
    [idle reconcileSenderSleep]; finish(idle);
    assert(!idle.displaySleeping && idle.lastPowerMode == RV_POWER_IDLE_SLEEP);
    int previousSpawns = atomic_load(&spawnCalls);
    [idle reconcileSenderSleep];
    assert(atomic_load(&spawnCalls) == previousSpawns); /* Failure retries are bounded. */
    atomic_store(&spawnResult, 0);
    idle.lastAutomaticSleepAttemptMs = 0;
    [idle reconcileSenderSleep]; finish(idle);
    assert(idle.displaySleeping && !idle.signalState.manual_off);
    assert(idle.cursorHidden);
    testPackedHDMI();
    testHDMIBrightness();
    testOnlyDisplayHandoff();
    /* Auto-dimming is recognised after two lower samples, ordinary dims and
     * a user change in either direction are not mistaken for it. */
    unsigned int below = 0;
    assert(!rv_display_brightness_dimmed(0.8, 0.8, &below) && below == 0);
    assert(!rv_display_brightness_dimmed(0.8, 0.79, &below) && below == 0); /* 1% is ambient noise */
    assert(!rv_display_brightness_dimmed(0.8, 0.7, &below) && below == 1);
    assert(rv_display_brightness_dimmed(0.8, 0.7, &below) && below >= 2);
    below = 0;
    assert(!rv_display_brightness_dimmed(0.8, 0.5, &below) && below == 1);
    assert(rv_display_brightness_dimmed(0.8, 0.5, &below));
    below = 0;
    assert(!rv_display_brightness_dimmed(0.8, 0.4, &below) && below == 1); /* user dim: baseline follows */
    assert(!rv_display_brightness_dimmed(0.8, 0.81, &below) && below == 0);
    below = 0;
    assert(!rv_display_brightness_dimmed(0.2, 0.18, &below) && below == 0); /* 2% at low level */
    assert(!rv_display_brightness_dimmed(0.2, 0.15, &below) && below == 1); /* low level still detected */
    assert(rv_display_brightness_dimmed(0.2, 0.15, &below));
    assert(!rv_display_brightness_dimmed(0, 0.2, &below));
    assert(!rv_display_brightness_dimmed(0.6, -1, &below));
    puts("Rescue controller: off/wake, idle/source resume, failure, expiry, stale completion, restart safety and auto-dimming detection passed (all power calls stubbed)");
} return 0; }
