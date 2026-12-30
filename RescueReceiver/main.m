#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import "DisplaySignalState.h"
#import "CaptureDeviceSelection.h"
#import "CaptureRecovery.h"
#import "HDMIFrame.h"
#import "../TargetBridge-Shared/DisplayPower.h"
#import "../TargetBridge-Shared/ReceiverDebug.h"
#import "../TargetBridge-Shared/ReceiverPowerSettings.h"

#include <dlfcn.h>
#include <errno.h>
#include <spawn.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static NSString * const RVNetworkActiveNotification = @"re.voyage.display.network-active";
static NSString * const RVNetworkRecoveringNotification = @"re.voyage.display.network-recovering";
static NSString * const RVNetworkInactiveNotification = @"re.voyage.display.network-inactive";
static NSString * const RVIdleDisplayMinutesKey = @"idleDisplaySleepMinutes.v1";

/* Dimming does not post a screen-sleep notification. Only compensate while
 * presenting a live input, never during the last frames before panel sleep. */
static const uint64_t RVBrightnessRecoverRetryMs = 5000;

typedef int (*TBBrightnessGet)(CGDirectDisplayID, float *);
typedef int (*TBBrightnessSet)(CGDirectDisplayID, float);
static void *RVBrightnessLibrary(void) {
    return dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/Versions/A/DisplayServices", RTLD_LAZY);
}
static BOOL RVReadDisplayBrightness(CGDirectDisplayID display, double *value) {
    void *lib = RVBrightnessLibrary();
    if (!lib) return NO;
    TBBrightnessGet get = (TBBrightnessGet)dlsym(lib, "DisplayServicesGetBrightness");
    float current = -1;
    BOOL result = get != NULL && get(display, &current) == 0 && isfinite(current) && current >= 0 && current <= 1;
    dlclose(lib);
    if (result) *value = current;
    return result;
}
static BOOL RVSetDisplayBrightness(CGDirectDisplayID display, double value) {
    void *lib = RVBrightnessLibrary();
    if (!lib) return NO;
    TBBrightnessSet set = (TBBrightnessSet)dlsym(lib, "DisplayServicesSetBrightness");
    BOOL result = set != NULL && set(display, (float)value) == 0;
    dlclose(lib);
    return result;
}

static uint64_t RVMonotonicMilliseconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void RVRescueStartupStage(NSString *stage, uint64_t began) {
    NSLog(@"Rescue startup: %@ +%llums", stage,
        (unsigned long long)(RVMonotonicMilliseconds() - began));
}

@interface RescueWindow : NSWindow
@property(nonatomic, copy) void (^onEscape)(void);
@property(nonatomic, copy) void (^onShortcut)(unsigned int);
@property(nonatomic) unsigned int shortcutHeld;
@end
@implementation RescueWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)keyDown:(NSEvent *)event {
    unsigned int action = 0, held = self.shortcutHeld;
    if (rv_receiver_shortcut(&held, event.keyCode, 1, event.isARepeat,
        (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl)) != 0, &action)) {
        self.shortcutHeld = held;
        if (action && self.onShortcut) self.onShortcut(action);
        return;
    }
    if (event.keyCode == 53 && self.onEscape) self.onEscape();
    // This is a display, not a text field. Forwarding an unhandled key to
    // NSResponder can play the system alert when the HDMI window takes focus.
}
- (void)keyUp:(NSEvent *)event {
    unsigned int action = 0, held = self.shortcutHeld;
    if (rv_receiver_shortcut(&held, event.keyCode, 0, 0, 0, &action)) {
        self.shortcutHeld = held;
        return;
    }
    [super keyUp:event];
}
@end

/* Separate process and AVFoundation pipeline: no TargetBridge socket, codec,
 * FFmpeg, SDL or network configuration is needed for HDMI rescue. */
@interface RescueController : NSObject <NSApplicationDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, NSWindowDelegate>
@property(nonatomic, strong) RescueWindow *window;
@property(nonatomic, strong) NSStatusItem *menuItem;
@property(nonatomic) BOOL hdmiFullscreen;
@property(nonatomic) BOOL fullscreenDismissed;
@property(nonatomic) NSApplicationPresentationOptions savedPresentationOptions;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, strong) AVCaptureSession *audioSession;
@property(nonatomic, strong) dispatch_queue_t captureQueue;
@property(nonatomic, strong) dispatch_queue_t audioCaptureQueue;
@property(nonatomic) NSUInteger audioGeneration;
@property(nonatomic) struct rv_capture_recovery captureRecovery;
@property(nonatomic) BOOL captureStartPending;
@property(nonatomic) BOOL captureStopPending;
@property(nonatomic) BOOL captureDiscoveryPending;
@property(nonatomic) NSUInteger captureDiscoveryGeneration;
@property(nonatomic) BOOL capturePermissionsReady;
@property(nonatomic) BOOL capturePermissionPending;
@property(nonatomic) BOOL setupVisible;
@property(nonatomic) BOOL hostSystemSleeping;
@property(nonatomic) BOOL diagnosticsEnabled;
@property(nonatomic) uint64_t diagnosticUpdatedMs;
@property(nonatomic) uint64_t hdmiFrameCount;
@property(atomic) uint64_t senderSleepBeganMs;
@property(nonatomic) BOOL hdmiBlackDuringSleep;
@property(nonatomic, strong) AVCaptureVideoPreviewLayer *preview;
@property(nonatomic, strong) AVCaptureAudioPreviewOutput *audioPreview;
@property(nonatomic, copy) NSString *audioID;
@property(nonatomic) BOOL cursorHidden;
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic, copy) NSString *videoFilter;
@property(nonatomic, copy) NSString *audioFilter;
@property(nonatomic) CFAbsoluteTime lastFrame;
@property(nonatomic) CFAbsoluteTime lastCaptureStart;
@property(nonatomic) BOOL showingVideo;
@property(nonatomic) BOOL captureInterrupted;
@property(nonatomic) IOPMAssertionID systemAssertion;
@property(nonatomic) IOPMAssertionID displayAssertion;
@property(nonatomic) IOPMAssertionID userActivityAssertion;
@property(nonatomic) IOReturn lastDisplayWakeError;
@property(nonatomic) struct rv_display_signal_state signalState;
@property(nonatomic) BOOL holdingDisplayAwake;
@property(nonatomic) BOOL networkVisible;
@property(nonatomic) enum rv_display_power_mode lastPowerMode;
@property(nonatomic, copy) NSString *powerRequestID;
@property(nonatomic) uint64_t lastPowerIssuedMs;
@property(nonatomic) BOOL displaySleeping;
@property(nonatomic) BOOL displaySleepPending;
@property(nonatomic) uint64_t lastAutomaticSleepAttemptMs;
@property(nonatomic) uint64_t lastPanelWakeCheckMs;
@property(nonatomic, strong) NSMenuItem *idleMenuItem;
@property(nonatomic) BOOL manualRescue;
@property(nonatomic, strong) NSView *debugBar;
@property(nonatomic, strong) NSArray<NSTextField *> *debugLines;
@property(nonatomic) double brightnessBaseline;
@property(nonatomic) unsigned int brightnessBelowCount;
@property(nonatomic) enum rv_display_signal_source brightnessSource;
@property(nonatomic) uint64_t brightnessNextCheckMs;

@end

@implementation RescueController

- (instancetype)init {
    self = [super init];
    if (self) {
        _captureQueue = dispatch_queue_create("re.voyage.rescue.session", DISPATCH_QUEUE_SERIAL);
        _audioCaptureQueue = dispatch_queue_create("re.voyage.rescue.audio", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    NSArray<NSString *> *args = NSProcessInfo.processInfo.arguments;
    for (NSString *arg in args) {
        if ([arg isEqualToString:@"--diagnostics"]) self.diagnosticsEnabled = YES;
        if ([arg hasPrefix:@"--video-name="]) self.videoFilter = [arg substringFromIndex:13];
        if ([arg hasPrefix:@"--audio-name="]) self.audioFilter = [arg substringFromIndex:13];
    }

    NSScreen *screen = NSScreen.mainScreen;
    self.window = [[RescueWindow alloc] initWithContentRect:screen.frame
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.delegate = self;
    __weak RescueController *weakSelf = self;
    self.window.onEscape = ^{
        RescueController *controller = weakSelf;
        controller.fullscreenDismissed = YES;
        [controller updateVideoPresentation:controller.showingVideo];
    };
    self.window.onShortcut = ^(unsigned int action) {
        NSString *name = action == RV_RECEIVER_SHORTCUT_DEBUG ? @RV_RECEIVER_DEBUG_TOGGLE_NOTIFICATION : @RV_RECEIVER_RESCUE_TOGGLE_NOTIFICATION;
        [[NSDistributedNotificationCenter defaultCenter] postNotificationName:name object:nil userInfo:nil deliverImmediately:YES];
    };
    self.menuItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.menuItem.button.title = @"HDMI";
    NSMenu *menu = [NSMenu new];
    NSMenuItem *fullscreen = [menu addItemWithTitle:@"显示 HDMI 全屏（Esc 返回桌面）" action:@selector(showHDMIFullscreen:) keyEquivalent:@""];
    fullscreen.target = self;
    NSMenuItem *retry = [menu addItemWithTitle:@"重新连接 HDMI" action:@selector(reconnectHDMI:) keyEquivalent:@""];
    retry.target = self;
    NSMenuItem *setup = [menu addItemWithTitle:@"初次配置／iMac 不睡眠…" action:@selector(showReceiverSetup:) keyEquivalent:@""];
    setup.target = self;
    self.idleMenuItem = [menu addItemWithTitle:@"无输入自动息屏…" action:@selector(showIdleDisplaySettings:) keyEquivalent:@""];
    self.idleMenuItem.target = self;
    self.menuItem.menu = menu;
    self.window.backgroundColor = NSColor.blackColor;
    self.window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                     NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.window.level = NSNormalWindowLevel - 1;
    self.window.opaque = YES;
    self.window.contentView.wantsLayer = YES;
    /* The preview fills the window, so only the uncovered area shows this:
     * the regular desktop backdrop reads as "off", not as a dark screen. */
    self.window.contentView.layer.backgroundColor = NSColor.windowBackgroundColor.CGColor;

    NSNotificationCenter *notifications = NSNotificationCenter.defaultCenter;
    [notifications addObserver:self selector:@selector(captureDeviceConnected:)
                          name:AVCaptureDeviceWasConnectedNotification object:nil];
    [notifications addObserver:self selector:@selector(captureDeviceDisconnected:)
                          name:AVCaptureDeviceWasDisconnectedNotification object:nil];
    [notifications addObserver:self selector:@selector(captureSessionRuntimeError:)
                          name:AVCaptureSessionRuntimeErrorNotification object:nil];
    [notifications addObserver:self selector:@selector(captureSessionWasInterrupted:)
                          name:AVCaptureSessionWasInterruptedNotification object:nil];
    [notifications addObserver:self selector:@selector(captureSessionInterruptionEnded:)
                          name:AVCaptureSessionInterruptionEndedNotification object:nil];
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
        selector:@selector(networkSignalChanged:)
        name:RVNetworkActiveNotification object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
        selector:@selector(networkSignalChanged:)
        name:RVNetworkInactiveNotification object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
        selector:@selector(displayPowerRequested:) name:@RV_POWER_REQUEST_NOTIFICATION object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
        selector:@selector(receiverRestarted:) name:@RV_RECEIVER_RESTART_NOTIFICATION object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
        selector:@selector(networkSignalChanged:) name:RVNetworkRecoveringNotification object:nil
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(hostSystemWillSleep:)
                     name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(screenPowerChanged:)
                     name:NSWorkspaceScreensDidSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(screenPowerChanged:)
                     name:NSWorkspaceScreensDidWakeNotification object:nil];
    [workspace addObserver:self selector:@selector(screenPowerChanged:)
                     name:NSWorkspaceDidWakeNotification object:nil];
    rv_display_signal_init(&_signalState);
    [NSUserDefaults.standardUserDefaults registerDefaults:@{RVIdleDisplayMinutesKey:@10}];
    [self configureIdleDisplaySleep];

    self.status = [NSTextField labelWithString:@"等待 HDMI/UVC 输入…"];
    self.status.textColor = NSColor.whiteColor;
    self.status.backgroundColor = NSColor.clearColor;
    self.status.font = [NSFont systemFontOfSize:24 weight:NSFontWeightMedium];
    self.status.alignment = NSTextAlignmentCenter;
    self.status.frame = NSMakeRect(0, NSMidY(screen.frame) - 24, NSWidth(screen.frame), 48);
    [self.window.contentView addSubview:self.status];
    self.debugBar = [[NSView alloc] initWithFrame:NSZeroRect];
    self.debugBar.wantsLayer = YES;
    self.debugBar.layer.backgroundColor = [NSColor colorWithWhite:0.03 alpha:0.90].CGColor;
    self.debugBar.hidden = YES;
    NSMutableArray *lines = [NSMutableArray new];
    for (int i = 0; i < 2; ++i) {
        NSTextField *line = [NSTextField labelWithString:@""];
        line.textColor = NSColor.whiteColor;
        line.font = [NSFont monospacedSystemFontOfSize:14 weight:NSFontWeightRegular];
        line.lineBreakMode = NSLineBreakByClipping;
        [self.debugBar addSubview:line]; [lines addObject:line];
    }
    self.debugLines = lines;
    [self.window.contentView addSubview:self.debugBar];
    [self layoutDebugBar];
    [self.window makeKeyAndOrderFront:nil];

    /* Keep the iMac responsive to USB/network while its display may sleep. */
    [self keepSystemResponsive];
    [NSTimer scheduledTimerWithTimeInterval:1.0 target:self
                                   selector:@selector(tick:) userInfo:nil repeats:YES];
    [self updateVideoPresentation:NO];
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@RV_RESCUE_READY_NOTIFICATION
        object:nil userInfo:nil deliverImmediately:YES];
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"receiverSetupCompleted.v1"]) {
        [self showReceiverSetup:nil];
    }
    [self requestCapturePermissions];
}

- (void)showReceiverSetup:(id)sender {
    (void)sender;
    if (self.setupVisible) return;
    self.setupVisible = YES;
    [self configureIdleDisplaySleep];
    [self updateVideoPresentation:self.showingVideo];
    [self presentHDMIFullscreen:NO];
    BOOL done = NO;
    NSString *feedback = @"";
    while (!done) {
        NSAlert *guide = [NSAlert new];
        guide.messageText = @"把这台 iMac 配置为显示器";
        guide.informativeText = [@"① 用雷电线或千兆网线连接两台 Mac，两端网络设为自动 DHCP。直连出现 169.254 地址是正常的；HDMI 另接 UVC 采集卡。\n\n② 配置 iMac 主机不睡眠，屏幕仍由 Rescue 单独管理。应用运行时也会阻止空闲主机睡眠；卸载会恢复本应用修改的电源值。\n\n③ 无键鼠时，先在系统共享设置启用屏幕共享，允许从 Sender 的『控制 iMac』入口操作。依次完成摄像头／麦克风权限选择后才进入 HDMI 全屏。\n\n" stringByAppendingString:feedback];
        [guide addButtonWithTitle:@"配置 iMac 不睡眠"];
        [guide addButtonWithTitle:@"打开网络设置"];
        [guide addButtonWithTitle:@"完成，继续授权"];
        NSModalResponse result = [guide runModal];
        if (result == NSAlertFirstButtonReturn) {
            feedback = RVReceiverPowerConfigure() ? @"✓ 已回读确认：iMac 主机睡眠已禁用。" : @"未完成电源配置，可重试；系统管理员授权由 macOS 处理。";
        } else if (result == NSAlertSecondButtonReturn) {
            [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.network"]];
            done = YES; // Return to the menu after changing settings.
        } else {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"receiverSetupCompleted.v1"];
            done = YES;
        }
    }
    self.setupVisible = NO;
    [self updateVideoPresentation:self.showingVideo];
}

- (void)configureIdleDisplaySleep {
    NSInteger minutes = [NSUserDefaults.standardUserDefaults integerForKey:RVIdleDisplayMinutesKey];
    if (minutes < 0 || minutes > 240) minutes = 10;
    rv_display_power_set_idle_timeout(&_signalState, (uint64_t)minutes * 60000, RVMonotonicMilliseconds());
    self.idleMenuItem.title = minutes ? [NSString stringWithFormat:@"无输入自动息屏：%ld 分钟…", (long)minutes] : @"无输入自动息屏：已停用…";
}

- (void)showIdleDisplaySettings:(id)sender {
    (void)sender;
    if (self.setupVisible) return;
    self.setupVisible = YES;
    [self configureIdleDisplaySleep];
    [self updateVideoPresentation:self.showingVideo];
    [self presentHDMIFullscreen:NO];
    NSString *feedback = @"";
    while (YES) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"无输入时自动关闭 iMac 显示器";
        alert.informativeText = [@"连续没有串流连接、也没有 HDMI 有效帧时息屏，主机继续运行。新连接或 HDMI 恢复后自动亮屏；手动关屏仍优先。\n\n等待分钟数（1–240，0 为停用，默认 10）：" stringByAppendingString:feedback];
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
        field.stringValue = [NSString stringWithFormat:@"%llu", (unsigned long long)(_signalState.idle_timeout_ms / 60000)];
        alert.accessoryView = field;
        [alert addButtonWithTitle:@"保存"];
        [alert addButtonWithTitle:@"取消"];
        if ([alert runModal] != NSAlertFirstButtonReturn) break;
        NSScanner *scanner = [NSScanner scannerWithString:field.stringValue];
        NSInteger value;
        if (![scanner scanInteger:&value] || !scanner.isAtEnd || value < 0 || value > 240) {
            feedback = @"\n请输入 0–240 之间的整数。";
            continue;
        }
        [NSUserDefaults.standardUserDefaults setInteger:value forKey:RVIdleDisplayMinutesKey];
        [NSUserDefaults.standardUserDefaults synchronize];
        break;
    }
    [self configureIdleDisplaySleep];
    self.setupVisible = NO;
    [self updateVideoPresentation:self.showingVideo];
}

- (void)requestCapturePermissions {
    self.capturePermissionsReady = NO;
    AVAuthorizationStatus camera = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (camera == AVAuthorizationStatusNotDetermined) {
        self.capturePermissionPending = YES;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            (void)granted;
            dispatch_async(dispatch_get_main_queue(), ^{ [self requestCapturePermissions]; });
        }];
        return;
    }
    if (camera != AVAuthorizationStatusAuthorized) {
        self.capturePermissionPending = NO;
        self.status.stringValue = @"请在系统设置中允许摄像头访问";
        return;
    }
    AVAuthorizationStatus microphone = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (microphone == AVAuthorizationStatusNotDetermined) {
        self.capturePermissionPending = YES;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            (void)granted;
            dispatch_async(dispatch_get_main_queue(), ^{ [self requestCapturePermissions]; });
        }];
        return;
    }
    self.capturePermissionPending = NO;
    self.capturePermissionsReady = YES;
    NSLog(@"Rescue capture permissions: camera=%ld, microphone=%ld", (long)camera, (long)microphone);
    [self findAndStartCapture];
}

- (AVCaptureDevice *)findDevice:(NSString *)mediaType filter:(NSString *)filter currentID:(NSString *)currentID {
    NSArray<AVCaptureDevice *> *devices;
    if ([mediaType isEqualToString:AVMediaTypeVideo]) {
        // Rescue only accepts external capture devices.
        devices = [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeExternalUnknown]
            mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionUnspecified].devices;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        devices = [AVCaptureDevice devicesWithMediaType:mediaType];
#pragma clang diagnostic pop
    }
    NSMutableArray *records = [NSMutableArray new];
    for (AVCaptureDevice *device in devices) {
        BOOL external;
        if ([mediaType isEqualToString:AVMediaTypeVideo]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            external = [device.deviceType isEqualToString:AVCaptureDeviceTypeExternalUnknown];
#pragma clang diagnostic pop
        } else {
            external = device.transportType != kAudioDeviceTransportTypeBuiltIn;
        }
        [records addObject:@{@"name": device.localizedName, @"id": device.uniqueID, @"external": @(external)}];
    }
    NSString *identifier = RVRescueSelectDevice(records, filter, currentID,
        [mediaType isEqualToString:AVMediaTypeAudio]);
    for (AVCaptureDevice *device in devices) {
        if ([device.uniqueID isEqualToString:identifier]) return device;
    }
    return nil;
}

- (void)findAndStartCapture {
    if (self.hostSystemSleeping || !self.capturePermissionsReady || self.captureDiscoveryPending || self.captureStartPending || self.captureStopPending) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.session && (self.session.isRunning || self.captureInterrupted)) {
        if (!rv_capture_should_restart(&_captureRecovery, now, self.lastCaptureStart,
                                       self.lastFrame, _signalState.sender_sleeping)) return;
        NSLog(@"Rescue UVC stalled; retry after %.0fs without frames", rv_capture_retry_delay(&_captureRecovery));
        rv_capture_retried(&_captureRecovery);
        [self stopCaptureSession];
        return;
    }
    uint64_t began = RVMonotonicMilliseconds();
    self.captureDiscoveryPending = YES;
    NSUInteger generation = ++self.captureDiscoveryGeneration;
    NSString *videoFilter = self.videoFilter, *audioFilter = self.audioFilter;
    NSString *videoID = self.videoID, *audioID = self.audioID;
    BOOL audioAllowed = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized;
    // Catalina's DAL initialization can wait seconds for VDCAssistant.
    // Keep its synchronous IPC off AppKit so power and permission UI respond.
    dispatch_async(self.captureQueue, ^{
        AVCaptureDevice *video = [self findDevice:AVMediaTypeVideo filter:videoFilter currentID:videoID];
        RVRescueStartupStage(@"video discovery", began);
        AVCaptureDevice *audio = audioAllowed ? [self findDevice:AVMediaTypeAudio filter:audioFilter currentID:audioID] : nil;
        RVRescueStartupStage(@"audio discovery", began);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.captureDiscoveryGeneration) return;
            self.captureDiscoveryPending = NO;
            if (self.hostSystemSleeping) return;
            [self startCaptureVideo:video audio:audio began:began];
        });
    });
}

- (void)startCaptureVideo:(AVCaptureDevice *)video audio:(AVCaptureDevice *)audio began:(uint64_t)began {
    if (!video) {
        if (self.session) [self stopCaptureSession];
        self.status.stringValue = @"等待可识别的 HDMI/UVC 采集卡…";
        return;
    }
    [self stopCaptureSession];
    // Wait for the previous device to close before opening another graph.
    // Catalina UVC stopRunning can take seconds; power ACKs must stay responsive.
    if (self.captureStopPending) return;
    self.videoID = video.uniqueID;

    NSError *error = nil;
    AVCaptureDeviceInput *videoInput = [AVCaptureDeviceInput deviceInputWithDevice:video error:&error];
    RVRescueStartupStage(@"video input opened", began);
    if (!videoInput) {
        self.status.stringValue = [NSString stringWithFormat:@"视频设备无法打开：%@", error.localizedDescription];
        return;
    }
    AVCaptureSession *session = [AVCaptureSession new];
    [session beginConfiguration];
    if ([session canAddInput:videoInput]) [session addInput:videoInput];
    // The default High preset may select the card's 4K/25 mode, which is
    // unnecessary for the Catalina iMac and can stall its UVC frame clock.
    if ([session canSetSessionPreset:AVCaptureSessionPreset1920x1080])
        session.sessionPreset = AVCaptureSessionPreset1920x1080;
    AVCaptureVideoDataOutput *frames = [AVCaptureVideoDataOutput new];
    frames.alwaysDiscardsLateVideoFrames = YES;
    if ([frames.availableVideoCVPixelFormatTypes containsObject:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)])
        frames.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    [frames setSampleBufferDelegate:self queue:dispatch_queue_create("re.voyage.rescue.frames", DISPATCH_QUEUE_SERIAL)];
    if ([session canAddOutput:frames]) [session addOutput:frames];

    [session commitConfiguration];
    RVRescueStartupStage(@"video configured", began);

    self.preview = [AVCaptureVideoPreviewLayer layerWithSession:session];
    self.preview.videoGravity = AVLayerVideoGravityResizeAspect;
    [self layoutVideoPreview];
    [self.window.contentView.layer insertSublayer:self.preview atIndex:0];
    self.session = session;
    RVRescueStartupStage(@"preview attached", began);
    self.lastFrame = 0;
    self.lastCaptureStart = CFAbsoluteTimeGetCurrent();
    self.showingVideo = NO;
    self.status.stringValue = @"等待 HDMI 画面…";
    self.captureStartPending = YES;
    dispatch_async(self.captureQueue, ^{
        RVRescueStartupStage(@"video startRunning begin", began);
        [session startRunning];
        RVRescueStartupStage(@"video startRunning end", began);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.session != session) return;
            self.captureStartPending = NO;
            self.lastCaptureStart = CFAbsoluteTimeGetCurrent();
            NSLog(@"Rescue video input: %@ (running=%d)", video.localizedName, session.isRunning);
            CMVideoDimensions dimensions = CMVideoFormatDescriptionGetDimensions(video.activeFormat.formatDescription);
            NSLog(@"Rescue capture format: %dx%d, preset=%@", dimensions.width, dimensions.height, session.sessionPreset);
        });
    });
    // UAC can block independently while its clock relocks. Never queue it
    // ahead of video startup completion or the next video close/reopen.
    [self configureAudioCapture:audio];
}

/* An AVCaptureVideoPreviewLayer does not resize itself with the window. Pin it
 * to the current bounds and fit the picture by aspect ratio so the HDMI image is
 * centred without cropping or spilling, including after leaving full screen. */
- (void)layoutVideoPreview {
    if (!self.preview || !self.window.contentView) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.preview.frame = self.window.contentView.bounds;
    self.preview.videoGravity = AVLayerVideoGravityResizeAspect;
    [CATransaction commit];
}

- (void)configureAudioCapture:(AVCaptureDevice *)audio {
    if (audio && [self.audioID isEqualToString:audio.uniqueID]) return;
    self.audioID = audio.uniqueID;
    NSUInteger generation = ++self.audioGeneration;
    self.audioPreview.volume = 0;
    self.audioPreview = nil;
    dispatch_async(self.audioCaptureQueue, ^{
        // This queue exclusively owns the UAC graph, including device opening.
        [self.audioSession stopRunning];
        self.audioSession = nil;
        if (!audio) return;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:audio error:nil];
        AVCaptureSession *graph = [AVCaptureSession new];
        AVCaptureAudioPreviewOutput *preview = [AVCaptureAudioPreviewOutput new];
        preview.volume = 0;
        if (!input || ![graph canAddInput:input]) return;
        [graph addInput:input];
        if (![graph canAddOutput:preview]) return;
        [graph addOutput:preview];
        self.audioSession = graph;
        [graph startRunning];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.audioGeneration != generation) return;
            self.audioPreview = preview;
            NSLog(@"Rescue audio input: %@ (running=%d)", audio.localizedName, graph.isRunning);
            [self updateVideoPresentation:self.showingVideo];
        });
    });
}

- (void)stopCaptureSession {
    self.captureDiscoveryGeneration += 1;
    self.captureDiscoveryPending = NO;
    [self configureAudioCapture:nil];
    AVCaptureSession *session = self.session;
    self.captureStartPending = NO;
    if (session) {
        self.captureStopPending = YES;
        dispatch_async(self.captureQueue, ^{
            [session stopRunning];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.captureStopPending = NO;
                [self findAndStartCapture];
            });
        });
    }
    self.session = nil;
    [self.preview removeFromSuperlayer];
    self.preview = nil;
    self.videoID = nil;
    self.lastFrame = 0;
    self.lastCaptureStart = 0;
    self.captureInterrupted = NO;
    [self updateVideoPresentation:NO];
}

- (void)captureDeviceDisconnected:(NSNotification *)notification {
    AVCaptureDevice *device = notification.object;
    if (![device isKindOfClass:AVCaptureDevice.class]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([device.uniqueID isEqualToString:self.audioID] && ![device.uniqueID isEqualToString:self.videoID]) {
            [self configureAudioCapture:nil];
            return;
        }
        if (![device.uniqueID isEqualToString:self.videoID]) return;
        NSLog(@"Rescue video device disconnected: %@", device.localizedName);
        [self stopCaptureSession];
        rv_capture_recovered(&self->_captureRecovery);
        self.status.stringValue = @"等待可识别的 HDMI/UVC 采集卡…";
    });
}

- (void)captureDeviceConnected:(NSNotification *)notification {
    if (![notification.object isKindOfClass:AVCaptureDevice.class]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.capturePermissionsReady &&
            [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized) {
            NSString *filter = self.audioFilter, *identifier = self.audioID;
            NSUInteger generation = self.audioGeneration;
            dispatch_async(self.captureQueue, ^{
                AVCaptureDevice *audio = [self findDevice:AVMediaTypeAudio filter:filter currentID:identifier];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (generation == self.audioGeneration && !self.hostSystemSleeping) [self configureAudioCapture:audio];
                });
            });
        }
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized)
            [self findAndStartCapture];
    });
}

- (void)captureSessionRuntimeError:(NSNotification *)notification {
    AVCaptureSession *session = notification.object;
    if (![session isKindOfClass:AVCaptureSession.class]) return;
    NSError *error = notification.userInfo[AVCaptureSessionErrorKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session != self.session) return;
        NSLog(@"Rescue capture session failed: %@", error.localizedDescription ?: @"unknown error");
        [self stopCaptureSession];
        self.status.stringValue = @"HDMI 采集暂不可用，正在重试…";
    });
}

- (void)captureSessionWasInterrupted:(NSNotification *)notification {
    AVCaptureSession *session = notification.object;
    if (![session isKindOfClass:AVCaptureSession.class]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session != self.session) return;
        NSLog(@"Rescue capture session interrupted");
        self.captureInterrupted = YES;
        self.lastFrame = 0;
        [self updateVideoPresentation:NO];
        self.status.stringValue = @"HDMI 采集暂时中断，等待恢复…";
    });
}

- (void)captureSessionInterruptionEnded:(NSNotification *)notification {
    AVCaptureSession *session = notification.object;
    if (![session isKindOfClass:AVCaptureSession.class]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session != self.session) return;
        NSLog(@"Rescue capture session interruption ended");
        self.captureInterrupted = NO;
        self.lastFrame = 0;
        self.lastCaptureStart = CFAbsoluteTimeGetCurrent();
        self.status.stringValue = @"重新连接 HDMI 画面…";
        [self findAndStartCapture];
    });
}

- (void)captureOutput:(AVCaptureOutput *)output
 didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
        fromConnection:(AVCaptureConnection *)connection {
    (void)connection;
    if (!CMSampleBufferIsValid(sampleBuffer) || !CMSampleBufferDataIsReady(sampleBuffer) ||
        !CMSampleBufferGetImageBuffer(sampleBuffer)) return;
    uint64_t frameMs = RVMonotonicMilliseconds();
    uint64_t sleepBegan = self.senderSleepBeganMs;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sampleBuffer);
    OSType format = CVPixelBufferGetPixelFormatType(pixels);
    BOOL blank = sleepBegan && RVIsBlackHDMIFrame(pixels);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self.session.outputs containsObject:output]) return;
        uint64_t now = RVMonotonicMilliseconds();
        if (now < frameMs || now - frameMs >= RV_HDMI_FRAME_TIMEOUT_MS) return;
        if (self.lastFrame == 0) NSLog(@"Rescue HDMI frames received (format=0x%08x)", format);
        self.lastFrame = CFAbsoluteTimeGetCurrent();
        self.hdmiFrameCount += 1;
        rv_capture_recovered(&self->_captureRecovery);
        // Transport liveness keeps UVC warm, but must not renew a lost HDMI signal.
        BOOL suppress = blank && sleepBegan == self.senderSleepBeganMs;
        if (suppress != self.hdmiBlackDuringSleep) {
            self.hdmiBlackDuringSleep = suppress;
            NSLog(@"Rescue HDMI black during Sender sleep=%d", suppress);
            if (suppress) self.audioPreview.volume = 0;
        }
        if (suppress) return;
        rv_display_signal_note_hdmi_frame(&self->_signalState, frameMs);
        if (!self.showingVideo || self.lastPowerMode == RV_POWER_SENDER_SLEEP)
            [self updateVideoPresentation:YES];
    });
}

- (void)networkSignalChanged:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self networkSignalChanged:notification]; });
        return;
    }
    NSNumber *connected = notification.userInfo[@"senderConnected"];
    NSNumber *updated = notification.userInfo[@"connectionUpdatedMs"];
    uint64_t now = RVMonotonicMilliseconds();
    if ([connected isKindOfClass:NSNumber.class] && [updated isKindOfClass:NSNumber.class]) {
        // A delayed heartbeat cannot undo a newer off/wake or hide HDMI.
        uint64_t sent = updated.unsignedLongLongValue;
        if (sent < self.lastPowerIssuedMs || sent < _signalState.connection_updated_ms ||
            !sent || sent > now || now - sent > RV_NETWORK_SIGNAL_TIMEOUT_MS) return;
        rv_display_signal_set_connection(&_signalState, connected.boolValue, sent, now);
    }
    self.networkVisible = [notification.name isEqualToString:RVNetworkActiveNotification];
    BOOL wasSleeping = _signalState.sender_sleeping;
    if (notification.userInfo[@"senderSleeping"] && notification.userInfo[@"manualOff"]) {
        _signalState.sender_sleeping = [notification.userInfo[@"senderSleeping"] boolValue];
        _signalState.manual_off = [notification.userInfo[@"manualOff"] boolValue];
    }
    if (wasSleeping && !_signalState.sender_sleeping) {
        self.lastCaptureStart = CFAbsoluteTimeGetCurrent();
        rv_capture_recovered(&_captureRecovery);
    }
    BOOL wasManualRescue = self.manualRescue;
    self.manualRescue = [notification.userInfo[@"manualRescue"] boolValue];
    self.debugBar.hidden = ![notification.userInfo[@"debugVisible"] boolValue];
    for (int i = 0; i < 2; ++i) {
        id text = notification.userInfo[i == 0 ? @"debugLine1" : @"debugLine2"];
        if (self.debugLines.count > (NSUInteger)i)
            self.debugLines[i].stringValue = [text isKindOfClass:NSString.class] ? text : @"";
    }
    if (self.manualRescue && !wasManualRescue) self.fullscreenDismissed = NO;
    [self layoutDebugBar];
    BOOL active = self.networkVisible || [notification.name isEqualToString:RVNetworkRecoveringNotification];
    id timestamp = notification.userInfo[@"frameMs"];
    uint64_t frameMs = [timestamp isKindOfClass:NSNumber.class] ? [timestamp unsignedLongLongValue] : 0;
    rv_display_signal_set_network(&_signalState, active, frameMs, now);
    [self updateVideoPresentation:self.showingVideo];
}

- (void)receiverRestarted:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self receiverRestarted:notification]; });
        return;
    }
    self.powerRequestID = nil;
    self.lastPowerIssuedMs = 0;
    self.networkVisible = NO;
    self.manualRescue = NO;
    self.debugBar.hidden = YES;
    rv_display_signal_init(&_signalState);
    [self configureIdleDisplaySleep];
    [self updateVideoPresentation:self.showingVideo];
}

- (void)replyToPowerRequest:(NSString *)requestID displayOn:(BOOL)on accepted:(BOOL)accepted {
    if (!requestID) return;
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@RV_POWER_RESULT_NOTIFICATION
        object:nil userInfo:@{@"requestID":requestID, @"displayOn":@(on), @"accepted":@(accepted)}
        deliverImmediately:YES];
}

- (void)displayPowerRequested:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self displayPowerRequested:notification]; });
        return;
    }
    NSDictionary *info = notification.userInfo;
    NSString *requestID = info[@"requestID"];
    NSNumber *on = info[@"displayOn"], *issued = info[@"issuedMs"];
    uint64_t now = RVMonotonicMilliseconds();
    if (![requestID isKindOfClass:NSString.class] || requestID.length == 0 || requestID.length > 128 ||
        ![on isKindOfClass:NSNumber.class] || (on.intValue != 0 && on.intValue != 1) ||
        ![issued isKindOfClass:NSNumber.class] || now < issued.unsignedLongLongValue ||
        now - issued.unsignedLongLongValue >= RV_POWER_REQUEST_TIMEOUT_MS ||
        issued.unsignedLongLongValue < self.lastPowerIssuedMs) return;
    self.lastPowerIssuedMs = issued.unsignedLongLongValue;
    self.powerRequestID = requestID;
    BOOL wasSleeping = _signalState.sender_sleeping;
    if (info[@"senderSleeping"] && info[@"manualOff"]) {
        _signalState.sender_sleeping = [info[@"senderSleeping"] boolValue];
        _signalState.manual_off = [info[@"manualOff"] boolValue];
    } else {
        rv_display_power_set_manual_off(&_signalState, !on.boolValue);
    }
    if (wasSleeping && !_signalState.sender_sleeping) {
        self.lastCaptureStart = CFAbsoluteTimeGetCurrent();
        rv_capture_recovered(&_captureRecovery);
    }
    if (on.boolValue) {
        [self configureIdleDisplaySleep]; /* Explicit wake earns a fresh idle interval. */
        self.holdingDisplayAwake = NO;
    }
    [self updateVideoPresentation:self.showingVideo];
    if (on.boolValue) {
        [self replyToPowerRequest:requestID displayOn:YES accepted:self.holdingDisplayAwake];
    } else if (self.lastPowerMode == RV_POWER_SENDER_SLEEP) {
        // ACK the Sender's intent, as with live HDMI. A transient pmset failure
        // must not make the Receiver cancel sleep after the Sender disconnects.
        [self reconcileSenderSleep];
        [self replyToPowerRequest:requestID displayOn:NO accepted:YES];
    } else if (!rv_display_power_is_off(self.lastPowerMode)) {
        // A Sender sleep ACK confirms its intent; live HDMI remains visible.
        [self replyToPowerRequest:requestID displayOn:NO accepted:self.holdingDisplayAwake];
    } else if (!self.displaySleepPending) {
        [self requestDisplaySleepAt:now requestID:requestID issuedMs:issued.unsignedLongLongValue];
    } else {
        /* A stale in-flight off operation must finish before accepting another. */
        rv_display_power_set_manual_off(&_signalState, 0);
        _signalState.sender_sleeping = 0;
        [self updateVideoPresentation:self.showingVideo];
        [self replyToPowerRequest:requestID displayOn:NO accepted:NO];
    }
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    if (self.hostSystemSleeping) return;
    [self keepSystemResponsive];
    // Also recover when a previously denied camera is allowed in Settings.
    if (!self.setupVisible && !self.capturePermissionsReady && !self.capturePermissionPending)
        [self requestCapturePermissions];
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized) {
        [self findAndStartCapture];
    }
    BOOL active = self.lastFrame > 0 && CFAbsoluteTimeGetCurrent() - self.lastFrame < 2.0;
    [self updateVideoPresentation:active];
    [self reconcileSenderSleep];
    [self maintainDisplayBrightness];
    uint64_t now = RVMonotonicMilliseconds();
    if (self.diagnosticsEnabled && now - self.diagnosticUpdatedMs >= 5000) {
        self.diagnosticUpdatedMs = now;
        NSLog(@"Rescue state: frames=%llu ageMs=%llu running=%d fullscreen=%d network=%d senderSleeping=%d power=%d",
            (unsigned long long)self.hdmiFrameCount,
            (unsigned long long)(_signalState.hdmi_frame_ms ? now - _signalState.hdmi_frame_ms : UINT64_MAX),
            self.session.isRunning, self.hdmiFullscreen, self.networkVisible,
            _signalState.sender_sleeping, self.lastPowerMode);
    }
}

- (BOOL)panelIsAsleep {
    // Sleeping displays can disappear from the active list but remain online.
    CGDirectDisplayID displays[32];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(32, displays, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; ++i)
            if (CGDisplayIsBuiltin(displays[i])) return CGDisplayIsAsleep(displays[i]) != 0;
    }
    return CGDisplayIsAsleep(CGMainDisplayID()) != 0;
}

- (void)reconcileSenderSleep {
    if (self.hostSystemSleeping || self.displaySleepPending || self.lastPowerMode == RV_POWER_MANUAL_OFF) return;
    uint64_t now = RVMonotonicMilliseconds();
    if (!rv_display_power_is_off(self.lastPowerMode)) {
        // The only display may have no keyboard to recover a missed physical wake.
        if (self.lastPanelWakeCheckMs && now - self.lastPanelWakeCheckMs < 5000) return;
        self.lastPanelWakeCheckMs = now;
        if (self.holdingDisplayAwake && [self panelIsAsleep]) {
            NSLog(@"Rescue panel still asleep with wake intent; retrying display wake");
            self.displaySleeping = YES;
            [self updateVideoPresentation:self.showingVideo];
        }
        return;
    }
    if (self.lastAutomaticSleepAttemptMs && now - self.lastAutomaticSleepAttemptMs < 5000) return;
    // A successful pmset exit is not proof the panel stayed dark.
    if ([self panelIsAsleep]) {
        if (self.lastAutomaticSleepAttemptMs)
            NSLog(@"Rescue panel sleep confirmed by CoreGraphics");
        self.lastAutomaticSleepAttemptMs = 0;
        self.displaySleeping = YES;
        return;
    }
    self.lastAutomaticSleepAttemptMs = now;
    [self requestDisplaySleepAt:now requestID:nil issuedMs:now];
}

- (NSNumber *)receiverBrightness {
    // The Receiver atomically saves the Sender's slider here. Do not undo a
    // deliberate reduction, including zero, as if it were macOS idle dimming.
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/TargetBridge Receiver/settings.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || data.length > 4096) return nil;
    id settings = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![settings isKindOfClass:NSDictionary.class] ||
        ![@[@1, @2] containsObject:settings[@"schemaVersion"]]) return nil;
    NSNumber *level = settings[@"brightness"];
    if (![level isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)level) == CFBooleanGetTypeID() ||
        !(level.doubleValue >= 0 && level.doubleValue <= 1)) return nil;
    return level;
}

- (BOOL)readLitPanel:(CGDirectDisplayID)display brightness:(double *)current {
    return CGDisplayIsBuiltin(display) && CGDisplayIsActive(display) && !CGDisplayIsAsleep(display) &&
        RVReadDisplayBrightness(display, current);
}

- (BOOL)restorePanel:(CGDirectDisplayID)display brightness:(double)target {
    return RVSetDisplayBrightness(display, target);
}

- (void)maintainDisplayBrightness {
    if (!self.brightnessSource || self.hostSystemSleeping || self.displaySleepPending ||
        self.displaySleeping || !self.holdingDisplayAwake || rv_display_power_is_off(self.lastPowerMode)) return;
    uint64_t now = RVMonotonicMilliseconds();
    if (now < self.brightnessNextCheckMs) return;
    const BOOL firstSample = !self.brightnessNextCheckMs;
    self.brightnessNextCheckMs = now + 1000;
    const CGDirectDisplayID display = CGMainDisplayID();
    double current = 0;
    if (![self readLitPanel:display brightness:&current]) {
        self.brightnessBelowCount = 0;
        self.brightnessNextCheckMs = now + RVBrightnessRecoverRetryMs;
        return;
    }
    BOOL hdmi = self.brightnessSource == RV_DISPLAY_SIGNAL_HDMI_FRAMES;
    if (firstSample) {
        NSNumber *saved = [self receiverBrightness];
        if (hdmi && self.brightnessBaseline <= 0 && saved) self.brightnessBaseline = saved.doubleValue;
        NSLog(@"Rescue brightness source=%@ actual=%.3f baseline=%.3f saved=%@",
              hdmi ? @"HDMI" : @"network", current, self.brightnessBaseline, saved);
    }
    if (current >= self.brightnessBaseline) {
        self.brightnessBaseline = current;
        self.brightnessBelowCount = 0;
        return;
    }
    if (!rv_display_brightness_dimmed(self.brightnessBaseline, current, &_brightnessBelowCount)) return;
    self.brightnessBelowCount = 0;
    NSNumber *saved = [self receiverBrightness];
    if (saved && fabs(saved.doubleValue - current) <= 0.01) {
        self.brightnessBaseline = current;
        return;
    }
    BOOL applied = [self restorePanel:display brightness:self.brightnessBaseline];
    self.brightnessNextCheckMs = now + RVBrightnessRecoverRetryMs;
    NSLog(@"Rescue brightness %@ from %.3f to %.3f (%@)", applied ? @"restored" : @"restore failed",
          current, self.brightnessBaseline, hdmi ? @"HDMI" : @"network");
}

- (void)keepSystemResponsive {
    /* Retry a failed assertion instead of letting an idle iMac suspend its
     * network listener just because its display was deliberately turned off. */
    if (self.systemAssertion == kIOPMNullAssertionID) {
        IOReturn result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep,
            kIOPMAssertionLevelOn, CFSTR("iMac ReVoyage input monitor"), &_systemAssertion);
        if (result != kIOReturnSuccess) self.systemAssertion = kIOPMNullAssertionID;
    }
}

- (void)screenPowerChanged:(NSNotification *)notification {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self screenPowerChanged:notification]; });
        return;
    }
    if ([notification.name isEqualToString:NSWorkspaceDidWakeNotification]) {
        self.hostSystemSleeping = NO;
        self.lastCaptureStart = CFAbsoluteTimeGetCurrent();
        NSLog(@"Rescue host system woke");
    }
    self.displaySleeping = [notification.name isEqualToString:NSWorkspaceScreensDidSleepNotification];
    self.holdingDisplayAwake = NO;
    if (self.displaySleeping) {
        // Waking into HDMI can initially report the dimmed level.
        self.brightnessBelowCount = 0;
        self.brightnessNextCheckMs = 0;
    }
    if ([notification.name isEqualToString:NSWorkspaceDidWakeNotification]) [self keepSystemResponsive];
    /* A late physical sleep can follow a successful wake request. Reconcile
     * with current intent; manual/Sender off still takes precedence. */
    [self updateVideoPresentation:self.showingVideo];
}

- (void)hostSystemWillSleep:(NSNotification *)notification {
    (void)notification;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self hostSystemWillSleep:nil]; });
        return;
    }
    self.hostSystemSleeping = YES;
    for (NSNumber *identifier in @[@(self.userActivityAssertion), @(self.displayAssertion), @(self.systemAssertion)])
        if (identifier.unsignedIntValue != kIOPMNullAssertionID) IOPMAssertionRelease(identifier.unsignedIntValue);
    self.userActivityAssertion = self.displayAssertion = self.systemAssertion = kIOPMNullAssertionID;
    NSLog(@"Rescue host system will sleep");
    // Release UVC/UAC ownership for an explicit host sleep. The normal Sender
    // sleep path keeps this iMac awake and its HDMI pipeline prewarmed.
    [self stopCaptureSession];
    [self updateVideoPresentation:self.showingVideo];
}

- (void)showHDMIFullscreen:(id)sender {
    (void)sender;
    self.fullscreenDismissed = NO;
    if (!self.manualRescue) {
        self.manualRescue = YES;
        [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@RV_RECEIVER_RESCUE_TOGGLE_NOTIFICATION
            object:nil userInfo:nil deliverImmediately:YES];
    }
    [self updateVideoPresentation:self.showingVideo];
}

- (void)reconnectHDMI:(id)sender {
    (void)sender;
    rv_capture_recovered(&_captureRecovery);
    [self stopCaptureSession];
    [self findAndStartCapture];
}

- (void)presentHDMIFullscreen:(BOOL)fullscreen {
    // The watchdog must not put HDMI above its own TCC permission dialog.
    if (self.capturePermissionPending || self.setupVisible) fullscreen = NO;
    if (!self.window || fullscreen == self.hdmiFullscreen) return;
    self.hdmiFullscreen = fullscreen;
    if (fullscreen) {
        self.savedPresentationOptions = NSApp.presentationOptions;
        [self.window setFrame:(self.window.screen ?: NSScreen.mainScreen).frame display:YES];
        self.window.level = NSStatusWindowLevel + 1;
        [NSApp activateIgnoringOtherApps:YES];
        NSApp.presentationOptions = NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar;
        [self.window makeKeyAndOrderFront:nil];
    } else {
        NSApp.presentationOptions = self.savedPresentationOptions;
        self.window.level = NSNormalWindowLevel - 1;
        [self.window orderBack:nil];
    }
}

- (void)updateVideoPresentation:(BOOL)active {
    if (self.hostSystemSleeping) {
        // A display-sleep notification is also emitted during host sleep.
        // Declaring user activity here immediately wakes the entire iMac.
        self.holdingDisplayAwake = NO;
        self.audioPreview.volume = 0;
        [self presentHDMIFullscreen:NO];
        return;
    }
    const uint64_t now = RVMonotonicMilliseconds();
    if (!!_signalState.sender_sleeping != (self.senderSleepBeganMs != 0)) {
        self.senderSleepBeganMs = _signalState.sender_sleeping ? now : 0;
        self.hdmiBlackDuringSleep = NO;
        NSLog(@"Rescue Sender sleeping=%d network=%d HDMI ageMs=%lld",
              _signalState.sender_sleeping, self.networkVisible,
              _signalState.hdmi_frame_ms ? (long long)(now - _signalState.hdmi_frame_ms) : -1LL);
    }
    if (self.setupVisible || self.capturePermissionPending)
        rv_display_power_set_idle_timeout(&_signalState, _signalState.idle_timeout_ms, now);
    enum rv_display_power_mode power = rv_display_power_update(&_signalState, now);
    if (power == RV_POWER_IDLE_SLEEP && self.lastPowerMode != RV_POWER_IDLE_SLEEP)
        NSLog(@"Rescue idle display sleep: no stream connection or HDMI frames for %llu seconds", (unsigned long long)(_signalState.idle_timeout_ms / 1000));
    if (power != RV_POWER_IDLE_SLEEP && self.lastPowerMode == RV_POWER_IDLE_SLEEP)
        NSLog(@"Rescue idle display resumed: source or explicit wake available");
    BOOL enteredRescue = power == RV_POWER_RESCUE_LOCK && self.lastPowerMode != RV_POWER_RESCUE_LOCK;
    self.lastPowerMode = power;
    unsigned int sources = rv_display_signal_active_sources(&_signalState, now);
    if (!self.networkVisible) sources &= ~RV_DISPLAY_SIGNAL_NETWORK;
    const BOOL hdmiVisible = active && (sources & RV_DISPLAY_SIGNAL_HDMI_FRAMES) &&
        !(sources & RV_DISPLAY_SIGNAL_NETWORK) && !rv_display_power_is_off(power);
    if (!active && !self.manualRescue) self.fullscreenDismissed = NO;
    [self presentHDMIFullscreen:(hdmiVisible || (self.manualRescue && !rv_display_power_is_off(power))) &&
        !self.fullscreenDismissed && !self.capturePermissionPending && !self.setupVisible];
    const BOOL anyInput = !self.fullscreenDismissed && sources != RV_DISPLAY_SIGNAL_NONE;
    // Never open UAC on the tail of the old HDMI signal as the socket closes.
    // A real fallback source can still recover audio without the Sender waking.
    const BOOL liveAfterSleep = !_signalState.sender_sleeping ||
        (!self.hdmiBlackDuringSleep && _signalState.hdmi_frame_ms >= self.senderSleepBeganMs &&
         _signalState.hdmi_frame_ms - self.senderSleepBeganMs >= RV_HDMI_RECOVERY_MS);
    enum rv_display_signal_source source = RV_DISPLAY_SIGNAL_NONE;
    if (!rv_display_power_is_off(power) && !self.setupVisible && !self.capturePermissionPending) {
        if (hdmiVisible && self.hdmiFullscreen && liveAfterSleep) source = RV_DISPLAY_SIGNAL_HDMI_FRAMES;
        else if (!_signalState.sender_sleeping && (sources & RV_DISPLAY_SIGNAL_NETWORK)) source = RV_DISPLAY_SIGNAL_NETWORK;
    }
    if (source != self.brightnessSource) {
        self.brightnessSource = source;
        self.brightnessBelowCount = 0;
        self.brightnessNextCheckMs = 0;
    }
    self.audioPreview.volume = hdmiVisible && liveAfterSleep && rv_display_signal_hdmi_audio_allowed(sources) ? 1.0f : 0.0f;
    const BOOL parkingPanel = rv_display_power_is_off(power) && !self.setupVisible && !self.capturePermissionPending;
    int cursorAction = rv_display_cursor_action(self.cursorHidden, anyInput || parkingPanel);
    if (cursorAction > 0 && CGDisplayHideCursor(CGMainDisplayID()) == kCGErrorSuccess) self.cursorHidden = YES;
    if (cursorAction < 0 && CGDisplayShowCursor(CGMainDisplayID()) == kCGErrorSuccess) self.cursorHidden = NO;
    self.showingVideo = active;
    self.status.hidden = active || (sources & RV_DISPLAY_SIGNAL_NETWORK) != 0;
    if (self.manualRescue && !active) self.status.stringValue = @"手动 Rescue：等待 HDMI/UVC 输入…（R 返回串流）";
    if (active) self.status.stringValue = @"救援锁定：保持亮屏，等待 HDMI / 网络画面…";

    if (rv_display_power_is_off(power)) {
        self.holdingDisplayAwake = NO;
        if (self.userActivityAssertion != kIOPMNullAssertionID) {
            IOPMAssertionRelease(self.userActivityAssertion);
            self.userActivityAssertion = kIOPMNullAssertionID;
        }
        if (self.displayAssertion != kIOPMNullAssertionID) {
            IOPMAssertionRelease(self.displayAssertion);
            self.displayAssertion = kIOPMNullAssertionID;
        }
        return; /* Frames/HDMI reconnects cannot override explicit off. */
    }
    self.lastAutomaticSleepAttemptMs = 0;
    const BOOL needsWake = enteredRescue || !self.holdingDisplayAwake || self.displaySleeping;
    IOReturn holdResult = kIOReturnSuccess;
    if (self.displayAssertion == kIOPMNullAssertionID) {
        holdResult = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep,
                                    kIOPMAssertionLevelOn, CFSTR("ReVoyage display / Rescue Lock"),
                                    &_displayAssertion);
        if (holdResult != kIOReturnSuccess) self.displayAssertion = kIOPMNullAssertionID;
    }
    BOOL wakeAccepted = YES;
    IOReturn wakeResult = kIOReturnSuccess;
    if (needsWake) {
        self.lastPanelWakeCheckMs = now;
        wakeResult = IOPMAssertionDeclareUserActivity(CFSTR("ReVoyage display awake / Rescue Lock"),
                                         kIOPMUserActiveLocal, &_userActivityAssertion);
        wakeAccepted = wakeResult == kIOReturnSuccess;
        if (wakeAccepted) self.displaySleeping = NO;
    }
    /* A hold alone cannot light an already sleeping screen. Negative ACKs
     * keep Sender recovery alive; failed local wakes retry on the next tick. */
    self.holdingDisplayAwake = wakeAccepted && self.displayAssertion != kIOPMNullAssertionID;
    IOReturn error = wakeResult != kIOReturnSuccess ? wakeResult : holdResult;
    if (error != self.lastDisplayWakeError) {
        NSLog(@"Display wake result: 0x%08x (hold=0x%08x, activity=0x%08x)",
              (unsigned)error, (unsigned)holdResult, (unsigned)wakeResult);
        self.lastDisplayWakeError = error;
    }
    /* No timeout, old LKG preference or HDMI content heuristic can sleep here. */
}

- (void)requestDisplaySleepAt:(uint64_t)now requestID:(NSString *)requestID issuedMs:(uint64_t)issuedMs {
    (void)now;
    self.displaySleepPending = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        pid_t pid = 0;
        char *argv[] = { "/usr/bin/pmset", "displaysleepnow", NULL };
        int result = posix_spawn(&pid, argv[0], NULL, NULL, argv, environ);
        int status = 0;
        if (result == 0) {
            pid_t waited;
            do { waited = waitpid(pid, &status, 0); } while (waited < 0 && errno == EINTR);
            result = waited == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : EIO;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.displaySleepPending = NO;
            self.displaySleeping = result == 0;
            uint64_t finished = RVMonotonicMilliseconds();
            BOOL current = !requestID || [self.powerRequestID isEqualToString:requestID];
            BOOL accepted = result == 0 && current && rv_display_power_is_off(rv_display_power_update(&self->_signalState, finished)) &&
                finished >= issuedMs && finished - issuedMs < RV_POWER_REQUEST_TIMEOUT_MS;
            if (current && !accepted && requestID) {
                rv_display_power_set_manual_off(&self->_signalState, 0);
                self->_signalState.sender_sleeping = 0;
            }
            /* Wake after a late/stale pmset completion if intent is now Awake. */
            [self updateVideoPresentation:self.showingVideo];
            [self replyToPowerRequest:requestID displayOn:NO accepted:accepted];
            NSLog(@"Display-off request %@: %@ (%d)", requestID ?: @"automatic", accepted ? @"accepted" : @"failed/expired", result);
        });
    });
}

- (void)layoutDebugBar {
    if (!self.window || self.debugLines.count != 2) return;
    NSRect bounds = self.window.contentView.bounds;
    CGFloat height = NSWidth(bounds) >= 1600 ? 70 : 56;
    self.debugBar.frame = NSMakeRect(0, NSHeight(bounds) - height, NSWidth(bounds), height);
    for (int i = 0; i < 2; ++i) {
        NSTextField *line = self.debugLines[i];
        CGFloat fontSize = NSWidth(bounds) >= 1600 ? 17 : 14;
        NSFont *font = [NSFont monospacedSystemFontOfSize:fontSize weight:NSFontWeightRegular];
        CGFloat width = [line.stringValue sizeWithAttributes:@{NSFontAttributeName:font}].width;
        if (width > NSWidth(bounds) - 24) fontSize *= (NSWidth(bounds) - 24) / width;
        line.font = [NSFont monospacedSystemFontOfSize:fontSize weight:NSFontWeightRegular];
        line.frame = NSMakeRect(12, height * (i == 0 ? 0.52 : 0.12), NSWidth(bounds) - 24, height * 0.4);
    }
}

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    [self layoutVideoPreview];
    [self layoutDebugBar];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [[NSDistributedNotificationCenter defaultCenter] removeObserver:self];
    [self presentHDMIFullscreen:NO];
    AVCaptureSession *session = self.session;
    AVCaptureSession *audioSession = self.audioSession;
    if (session) dispatch_async(self.captureQueue, ^{ [session stopRunning]; [audioSession stopRunning]; });
    self.audioPreview.volume = 0.0f;
    if (self.cursorHidden) { CGDisplayShowCursor(CGMainDisplayID()); self.cursorHidden = NO; }
    if (self.displayAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(self.displayAssertion);
    if (self.systemAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(self.systemAssertion);
}
@end

int main(int argc, const char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        for (NSString *arg in NSProcessInfo.processInfo.arguments) {
            if ([arg isEqualToString:@"--list-devices"]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                for (AVCaptureDevice *device in [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo])
                    printf("video: %s\n", device.localizedName.UTF8String);
                for (AVCaptureDevice *device in [AVCaptureDevice devicesWithMediaType:AVMediaTypeAudio])
                    printf("audio: %s\n", device.localizedName.UTF8String);
#pragma clang diagnostic pop
                return 0;
            }
        }
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        RescueController *controller = [RescueController new];
        app.delegate = controller;
        [app run];
    }
    return 0;
}
