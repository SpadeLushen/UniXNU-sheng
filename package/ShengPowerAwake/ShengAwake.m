// SPDX-License-Identifier: MIT
#import <Cocoa/Cocoa.h>
#import <errno.h>
#import <sys/sysctl.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import "AwakePanel.h"

static NSString *const ACModeKey = @"ACMode";

typedef NS_ENUM(NSInteger, ACMode) { ACAllowSleep, ACPreventIdle, ACBackground };
typedef NS_ENUM(NSInteger, BatteryChoice) {
    BatteryAllowSleep, BatteryOneHour, BatteryFourHours, BatteryUntilLogout, BatteryBackground
};

typedef NS_ENUM(NSInteger, Supply) { Unknown, Adapter, Battery };

static Supply currentSupply(void) {
    CFTypeRef snapshot = IOPSCopyPowerSourcesInfo();
    if (!snapshot) return Unknown;
    CFStringRef source = IOPSGetProvidingPowerSourceType(snapshot);
    Supply result = Unknown;
    if (source && CFEqual(source, CFSTR(kIOPSACPowerValue))) result = Adapter;
    if (source && CFEqual(source, CFSTR(kIOPSBatteryPowerValue))) result = Battery;
    CFRelease(snapshot);
    return result;
}

static void setAssertion(IOPMAssertionID *token, BOOL enabled, CFStringRef type, CFStringRef reason) {
    if (enabled == (*token != kIOPMNullAssertionID)) return;
    IOPMAssertionID next = kIOPMNullAssertionID;
    IOReturn result = enabled
        ? IOPMAssertionCreateWithName(type, kIOPMAssertionLevelOn, reason, &next)
        : IOPMAssertionRelease(*token);
    if (result == kIOReturnSuccess) *token = next;
    else NSLog(@"%@ %@ failed: 0x%x", enabled ? @"Request" : @"Release", type, result);
}

@interface ShengAwake : NSObject <NSApplicationDelegate, NSPopoverDelegate> {
    NSStatusItem *_status;
    NSPopover *_panel;
    BOOL _displayOffRequested;
    NSTimer *_displayOffTimer;
    NSTextField *_summary, *_acHeader, *_batteryHeader, *_acNote, *_batteryNote;
    NSArray<NSButton *> *_acChoices, *_choices;
    BatteryChoice _batteryChoice;
    NSDate *_deadline;
    NSTimer *_expiry;
    NSTimer *_lidRenewal;
    BOOL _lidHeld, _lidUnsupported;
    int _lidError;
    CFRunLoopSourceRef _powerEvents;
    IOPMAssertionID _idle, _network;
}
- (void)refresh;
@end

static void powerChanged(void *context) {
    @autoreleasepool { [(__bridge ShengAwake *)context refresh]; }
}

static NSArray<NSButton *> *modeButtons(NSArray<NSString *> *labels, id target, SEL action) {
    NSMutableArray<NSButton *> *buttons = [NSMutableArray array];
    for (NSString *label in labels) {
        NSButton *button = [NSButton radioButtonWithTitle:label target:target action:action];
        button.tag = buttons.count;
        [buttons addObject:button];
    }
    return buttons;
}

@implementation ShengAwake
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    // 1.0 stored a Boolean. An absent preference meant idle prevention was on.
    NSNumber *legacy = [prefs objectForKey:@"KeepAwakeOnAC"];
    ACMode previous = legacy && !legacy.boolValue ? ACAllowSleep : ACPreventIdle;
    [prefs registerDefaults:@{ACModeKey: @(previous)}];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    _status.button.target = self;
    _status.button.action = @selector(togglePanel:);
    _summary = [NSTextField labelWithString:@""];
    _acHeader = [NSTextField labelWithString:@""];
    _batteryHeader = [NSTextField labelWithString:@""];
    _acNote = [NSTextField labelWithString:@""];
    _batteryNote = [NSTextField labelWithString:@""];
    _acChoices = modeButtons(@[@"允许自动睡眠", @"阻止自动睡眠", @"保持后台在线"], self, @selector(chooseAC:));
    _choices = modeButtons(@[@"允许自动睡眠", @"阻止自动睡眠 1 小时", @"阻止自动睡眠 4 小时",
                             @"阻止自动睡眠至退出登录", @"保持后台在线"], self, @selector(chooseBattery:));
    NSButton *off = [NSButton buttonWithTitle:@"立即关闭屏幕" target:self action:@selector(displayOff:)];
    NSButton *quit = [NSButton buttonWithTitle:@"退出 Sheng Awake" target:NSApp action:@selector(terminate:)];
    NSViewController *content = [NSViewController new];
    content.view = makeAwakePanel(_summary, _acHeader, _acChoices, _acNote,
                                  _batteryHeader, _choices, _batteryNote, off, quit);
    _panel = [NSPopover new];
    _panel.contentViewController = content;
    _panel.contentSize = content.view.frame.size;
    _panel.behavior = NSPopoverBehaviorTransient;
    _panel.delegate = self;
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(cancelDisplayOff:)
        name:NSWorkspaceScreensDidSleepNotification object:nil];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(cancelDisplayOff:)
        name:NSWorkspaceWillSleepNotification object:nil];
    _powerEvents = IOPSNotificationCreateRunLoopSource(powerChanged, (__bridge void *)self);
    if (_powerEvents) CFRunLoopAddSource(CFRunLoopGetMain(), _powerEvents, kCFRunLoopCommonModes);
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(didWake:)
        name:NSWorkspaceDidWakeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didWake:)
        name:NSSystemClockDidChangeNotification object:nil];
    [self refresh];
    [self listenForDisplayTaps];
}

// Only the matching sheng kernel exposes this one-reader, read-only interface.
// It blocks until release, interruption or timeout. Never block the UI thread.
- (void)listenForDisplayTaps {
    [NSThread detachNewThreadWithBlock:^{
        for (;;) {
            uint64_t event = 0;
            size_t size = sizeof(event);
            if (sysctlbyname("kern.unixnu_display_tap", &event, &size, NULL, 0) != 0) {
                int error = errno;
                if (error == EINTR) continue;
                if (error == EBUSY) {
                    // An older copy can still be running briefly during replacement.
                    [NSThread sleepForTimeInterval:2];
                    continue;
                }
                if (error != ENOENT && error != ENOTSUP)
                    NSLog(@"Display tap listener unavailable: %d", error);
                return;
            }
            if (size != sizeof(event)) return;
            if (event != 1) continue;
            @autoreleasepool {
                NSDate *received = [NSDate date];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (received.timeIntervalSinceNow < -1.0) return;
                    if (self->_panel.shown) {
                        [self displayOff:nil];
                    } else if (!self->_displayOffTimer && !self->_displayOffRequested) {
                        // The driver consumed the entire press; no keyboard up will follow.
                        [self sleepDisplay:nil];
                    }
                });
            }
        }
    }];
}

- (void)togglePanel:(NSStatusBarButton *)sender {
    [self cancelDisplayOff:nil];
    if (_panel.shown) {
        [_panel performClose:sender];
        return;
    }
    [self refresh];
    [NSApp activate];
    [_panel showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMinY];
}

- (void)chooseAC:(NSButton *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.tag forKey:ACModeKey];
    [self refresh];
}

- (void)chooseBattery:(NSButton *)item {
    _batteryChoice = item.tag;
    _deadline = nil;
    if (_batteryChoice == BatteryOneHour || _batteryChoice == BatteryFourHours) {
        NSInteger hours = _batteryChoice == BatteryOneHour ? 1 : 4;
        _deadline = [NSDate dateWithTimeIntervalSinceNow:3600 * hours];
    }
    [self scheduleExpiry];
    [self refresh];
}

- (void)scheduleExpiry {
    [_expiry invalidate];
    _expiry = nil;
    if (!_deadline) return;
    _expiry = [[NSTimer alloc] initWithFireDate:_deadline interval:0 repeats:NO block:^(NSTimer *timer) {
        [self refresh];
    }];
    [NSRunLoop.mainRunLoop addTimer:_expiry forMode:NSRunLoopCommonModes];
}

- (void)didWake:(NSNotification *)note {
    [self scheduleExpiry];
    [self refresh];
}

// The kernel holds a 60 s lease, not a preference. Renew on the main loop
// so an unresponsive app cannot leave the tablet running in a closed bag.
- (void)updateLidLease:(BOOL)wanted {
    if (_lidUnsupported) return;
    if (!wanted) {
        [_lidRenewal invalidate];
        _lidRenewal = nil;
        _lidError = 0;
        if (!_lidHeld) return;
    }

    int value = wanted ? 1 : 0;
    int rc = sysctlbyname("kern.unixnu_lid_background", NULL, NULL, &value, sizeof(value));
    int error = rc == 0 ? 0 : errno;
    if (error == ENOENT || error == ENOTSUP) {
        // An older image still supports all existing power and display controls.
        _lidUnsupported = YES;
        [_lidRenewal invalidate];
        _lidRenewal = nil;
        _lidHeld = NO;
        _lidError = 0;
        return;
    }
    if (!error) _lidHeld = wanted;
    if (error && error != _lidError) NSLog(@"Lid policy request failed: %d", error);
    _lidError = error;
    if (wanted && !_lidRenewal) {
        _lidRenewal = [NSTimer timerWithTimeInterval:15 target:self
            selector:@selector(renewLid:) userInfo:nil repeats:YES];
        [NSRunLoop.mainRunLoop addTimer:_lidRenewal forMode:NSRunLoopCommonModes];
    }
}

- (void)renewLid:(NSTimer *)timer {
    // Re-read the current source instead of renewing a stale AC preference.
    [self refresh];
}

- (void)refresh {
    if (_deadline && _deadline.timeIntervalSinceNow <= 0) {
        _batteryChoice = BatteryAllowSleep;
        _deadline = nil;
        [self scheduleExpiry];
    }
    Supply supply = currentSupply();
    ACMode ac = [NSUserDefaults.standardUserDefaults integerForKey:ACModeKey];
    BOOL wantIdle = _powerEvents && ((supply == Adapter && ac != ACAllowSleep) ||
                                     (supply == Battery && _batteryChoice != BatteryAllowSleep));
    // The network request is independent of the idle timer and never implies connectivity.
    BOOL wantNetwork = _powerEvents && ((supply == Adapter && ac == ACBackground) ||
                                        (supply == Battery && _batteryChoice == BatteryBackground));
    setAssertion(&_idle, wantIdle, kIOPMAssertPreventUserIdleSystemSleep, CFSTR("Sheng Awake"));
    setAssertion(&_network, wantNetwork, kIOPMAssertNetworkClientActive, CFSTR("Sheng Awake: remote access"));

    [self updateLidLease:wantNetwork && _network && _idle];

    _acHeader.stringValue = supply == Adapter ? @"接电时 · 当前" : @"接电时 · 预设";
    _batteryHeader.stringValue = supply == Battery ? @"使用电池时 · 当前" : @"使用电池时 · 预设";
    for (NSButton *item in _acChoices) {
        item.state = item.tag == ac ? NSControlStateValueOn : NSControlStateValueOff;
    }
    for (NSButton *item in _choices) {
        item.state = item.tag == _batteryChoice ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSString *automatic = @"屏幕和系统都按原有设置休眠。";
    NSString *idleOnly = @"屏幕照常熄灭。短按电源键仍可能让系统睡眠。";
    _acNote.stringValue = ac == ACBackground ? @"熄屏后尽量维持连接，可能延迟手动睡眠。"
                                            : (ac == ACPreventIdle ? idleOnly : automatic);
    if (_batteryChoice == BatteryBackground) {
        _batteryNote.stringValue = @"更耗电，退出应用后结束。电源键仍可能断网，建议用「立即关闭屏幕」。";
    } else if (_deadline) {
        NSString *end = [NSDateFormatter localizedStringFromDate:_deadline dateStyle:NSDateFormatterNoStyle
                                                         timeStyle:NSDateFormatterShortStyle];
        _batteryNote.stringValue = [NSString stringWithFormat:@"计时至 %@，接电时也计时。\n屏幕照常熄灭，电源键仍可能让系统睡眠。", end];
    } else {
        _batteryNote.stringValue = _batteryChoice == BatteryAllowSleep ? automatic : idleOnly;
    }
    NSString *power = supply == Adapter ? @"已接电" : @"使用电池";
    NSString *mode = _idle ? @"阻止自动睡眠" : @"允许自动睡眠";
    if (_network) mode = @"保持后台唤醒";
    NSString *title = [NSString stringWithFormat:@"%@ · %@", power, mode];
    if (!_powerEvents || supply == Unknown) title = @"无法获取电源状态";
    else if (wantNetwork && !_network) title = _idle ? @"后台唤醒失败 · 仅阻止自动睡眠" : @"后台唤醒失败";
    else if (!wantNetwork && _network) title = @"未能解除后台唤醒";
    else if (wantIdle != (_idle != 0)) title = @"无法切换防睡眠状态";
    else if (_lidError) title = wantNetwork ? @"后台唤醒 · 合盖请求失败" : @"合盖请求释放失败";
    else if (_lidHeld) title = [NSString stringWithFormat:@"%@ · 合盖时保持后台唤醒", power];
    else if (wantNetwork && _lidUnsupported) title = [NSString stringWithFormat:@"%@ · 后台唤醒（不含合盖）", power];
    _summary.stringValue = title;
    _status.button.toolTip = title;
    NSImage *image = _network ? [NSImage imageWithSystemSymbolName:@"cup.and.heat.waves.fill"
                                           accessibilityDescription:title] : nil;
    _status.button.image = image ?: [NSImage imageWithSystemSymbolName:(_idle || _network) ? @"cup.and.saucer.fill" : @"cup.and.saucer"
                                             accessibilityDescription:title];
}

- (void)cancelDisplayOff:(NSNotification *)notification {
    _displayOffRequested = NO;
    [_displayOffTimer invalidate];
    _displayOffTimer = nil;
}

- (void)displayOff:(NSButton *)sender {
    if (_displayOffRequested || _displayOffTimer) return;
    _displayOffRequested = YES;
    [_panel close];
}

- (void)popoverDidClose:(NSNotification *)notification {
    if (!_displayOffRequested) return;
    _displayOffRequested = NO;
    // On sheng, input activity reached powerd up to 1.12 s after the tap.
    // Let the closing animation and queued events finish before a single sleep request.
    _displayOffTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 target:self
        selector:@selector(sleepDisplay:) userInfo:nil repeats:NO];
}

- (void)sleepDisplay:(NSTimer *)timer {
    _displayOffTimer = nil;
    if (_panel.shown) return;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pmset"];
    task.arguments = @[@"displaysleepnow"];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) [NSApp presentError:error];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self cancelDisplayOff:nil];
    [_expiry invalidate];
    [self updateLidLease:NO];
    if (_network) IOPMAssertionRelease(_network);
    if (_idle) IOPMAssertionRelease(_idle);
    if (_powerEvents) {
        CFRunLoopSourceInvalidate(_powerEvents);
        CFRelease(_powerEvents);
    }
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        __attribute__((objc_precise_lifetime)) ShengAwake *delegate = [ShengAwake new];
        app.delegate = delegate;
        [app run];
        app.delegate = nil;
    }
    return 0;
}
