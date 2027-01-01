// SPDX-License-Identifier: MIT
#import <Cocoa/Cocoa.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

static NSString *const ACModeKey = @"ACMode";

typedef NS_ENUM(NSInteger, ACMode) { ACAllowSleep, ACPreventIdle, ACBackground };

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

@interface ShengAwake : NSObject <NSApplicationDelegate, NSMenuDelegate> {
    NSStatusItem *_status;
    NSMenuItem *_summary, *_sleepNote, *_acHeader, *_batteryHeader;
    NSMutableArray<NSMenuItem *> *_acChoices, *_choices;
    NSInteger _minutes;
    NSDate *_deadline;
    NSTimer *_expiry;
    CFRunLoopSourceRef _powerEvents;
    IOPMAssertionID _idle, _network;
}
- (void)refresh;
@end

static void powerChanged(void *context) {
    @autoreleasepool { [(__bridge ShengAwake *)context refresh]; }
}

static NSAttributedString *styledMenuText(NSString *text, NSFont *font) {
    return [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
    }];
}

static NSMenuItem *noteItem(NSString *text) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:text action:nil keyEquivalent:@""];
    item.enabled = NO;
    item.attributedTitle = styledMenuText(text, [NSFont systemFontOfSize:NSFont.smallSystemFontSize]);
    return item;
}

@implementation ShengAwake
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    // 1.0 stored a Boolean. An absent preference meant idle prevention was on.
    NSNumber *legacy = [prefs objectForKey:@"KeepAwakeOnAC"];
    ACMode previous = legacy && !legacy.boolValue ? ACAllowSleep : ACPreventIdle;
    [prefs registerDefaults:@{ACModeKey: @(previous)}];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Sheng Awake"];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    _summary = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    _summary.enabled = NO;
    [menu addItem:noteItem(@"屏幕仍按系统设置自动熄灭")];
    _sleepNote = noteItem(@"");
    [menu addItem:_sleepNote];
    [menu addItem:NSMenuItem.separatorItem];
    _acHeader = [NSMenuItem sectionHeaderWithTitle:@"接电时"];
    [menu addItem:_acHeader];
    _acChoices = [NSMutableArray array];
    NSArray *acLabels = @[@"允许自动睡眠", @"阻止自动睡眠", @"保持后台在线"];
    for (NSInteger mode = ACAllowSleep; mode <= ACBackground; ++mode) {
        NSMenuItem *item = [menu addItemWithTitle:acLabels[mode] action:@selector(chooseAC:) keyEquivalent:@""];
        item.tag = mode;
        item.target = self;
        [_acChoices addObject:item];
    }
    _acChoices[ACBackground].toolTip = @"仅接电时生效。熄屏后尽量维持远程连接，可能延迟手动睡眠。";
    [menu addItem:NSMenuItem.separatorItem];
    _batteryHeader = [NSMenuItem sectionHeaderWithTitle:@"使用电池时"];
    [menu addItem:_batteryHeader];
    _choices = [NSMutableArray array];
    NSArray *labels = @[@"允许自动睡眠", @"阻止自动睡眠 1 小时", @"阻止自动睡眠 4 小时", @"阻止自动睡眠至退出登录"];
    const NSInteger minutes[] = {0, 60, 240, -1};
    for (NSUInteger i = 0; i < labels.count; ++i) {
        NSMenuItem *item = [menu addItemWithTitle:labels[i] action:@selector(chooseBattery:) keyEquivalent:@""];
        item.tag = minutes[i];
        item.target = self;
        [_choices addObject:item];
    }
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItemWithTitle:@"立即关闭屏幕" action:@selector(displayOff:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"退出 Sheng Awake" action:@selector(terminate:) keyEquivalent:@""].target = NSApp;
    _status.menu = menu;
    _powerEvents = IOPSNotificationCreateRunLoopSource(powerChanged, (__bridge void *)self);
    if (_powerEvents) CFRunLoopAddSource(CFRunLoopGetMain(), _powerEvents, kCFRunLoopCommonModes);
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(didWake:)
        name:NSWorkspaceDidWakeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didWake:)
        name:NSSystemClockDidChangeNotification object:nil];
    [self refresh];
}

- (void)chooseAC:(NSMenuItem *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.tag forKey:ACModeKey];
    [self refresh];
}

- (void)chooseBattery:(NSMenuItem *)item {
    _minutes = item.tag;
    _deadline = _minutes > 0 ? [NSDate dateWithTimeIntervalSinceNow:60 * _minutes] : nil;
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

- (void)menuWillOpen:(NSMenu *)menu { [self refresh]; }

- (void)refresh {
    if (_deadline && _deadline.timeIntervalSinceNow <= 0) {
        _minutes = 0;
        _deadline = nil;
        [self scheduleExpiry];
    }
    Supply supply = currentSupply();
    ACMode ac = [NSUserDefaults.standardUserDefaults integerForKey:ACModeKey];
    BOOL wantIdle = _powerEvents && ((supply == Adapter && ac != ACAllowSleep) ||
                                     (supply == Battery && _minutes != 0));
    // DarkWake ignores idle prevention. Never carry the extra request onto battery.
    BOOL wantNetwork = _powerEvents && supply == Adapter && ac == ACBackground;
    setAssertion(&_idle, wantIdle, kIOPMAssertPreventUserIdleSystemSleep, CFSTR("Sheng Awake"));
    setAssertion(&_network, wantNetwork, kIOPMAssertNetworkClientActive, CFSTR("Sheng Awake: AC remote access"));

    _acHeader.title = supply == Adapter ? @"接电时（当前）" : @"接电时";
    _batteryHeader.title = supply == Battery ? @"使用电池时（当前）" : @"使用电池时";
    for (NSMenuItem *item in _acChoices) {
        item.state = item.tag == ac ? NSControlStateValueOn : NSControlStateValueOff;
    }
    for (NSMenuItem *item in _choices) {
        item.state = item.tag == _minutes ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSString *power = supply == Adapter ? @"已接电" : @"使用电池";
    NSString *mode = _idle ? @"阻止自动睡眠" : @"允许自动睡眠";
    if (_network) mode = @"保持后台唤醒";
    NSString *note = _network ? @"熄屏后尽量维持连接，可能延迟手动睡眠" : @"短按电源键仍可能让系统睡眠";
    _sleepNote.title = note;
    _sleepNote.attributedTitle = styledMenuText(note, [NSFont systemFontOfSize:NSFont.smallSystemFontSize]);
    if (_deadline) {
        NSString *end = [NSDateFormatter localizedStringFromDate:_deadline dateStyle:NSDateFormatterNoStyle
                                                         timeStyle:NSDateFormatterShortStyle];
        mode = [mode stringByAppendingFormat:@" · 电池定时至 %@", end];
    }
    NSString *title = [NSString stringWithFormat:@"%@ · %@", power, mode];
    if (!_powerEvents || supply == Unknown) title = @"无法获取电源状态";
    else if (wantNetwork && !_network) title = _idle ? @"后台唤醒失败 · 仅阻止自动睡眠" : @"后台唤醒失败";
    else if (!wantNetwork && _network) title = @"未能解除后台唤醒";
    else if (wantIdle != (_idle != 0)) title = @"无法切换防睡眠状态";
    _summary.title = title;
    _summary.attributedTitle = styledMenuText(title, [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightMedium]);
    _status.button.toolTip = title;
    NSImage *image = _network ? [NSImage imageWithSystemSymbolName:@"cup.and.heat.waves.fill"
                                           accessibilityDescription:title] : nil;
    _status.button.image = image ?: [NSImage imageWithSystemSymbolName:(_idle || _network) ? @"cup.and.saucer.fill" : @"cup.and.saucer"
                                             accessibilityDescription:title];
}

- (void)displayOff:(NSMenuItem *)sender {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pmset"];
    task.arguments = @[@"displaysleepnow"];
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) [NSApp presentError:error];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [_expiry invalidate];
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
