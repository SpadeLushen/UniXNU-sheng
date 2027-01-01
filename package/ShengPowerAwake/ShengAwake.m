// SPDX-License-Identifier: MIT
#import <Cocoa/Cocoa.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/pwr_mgt/IOPMLib.h>

static NSString *const ACEnabled = @"KeepAwakeOnAC";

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

@interface ShengAwake : NSObject <NSApplicationDelegate, NSMenuDelegate> {
    NSStatusItem *_status;
    NSMenuItem *_summary, *_ac;
    NSMutableArray<NSMenuItem *> *_choices;
    NSInteger _minutes;
    NSDate *_deadline;
    NSTimer *_expiry;
    CFRunLoopSourceRef _powerEvents;
    IOPMAssertionID _assertion;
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
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ACEnabled: @YES}];
    _status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Sheng Awake"];
    menu.autoenablesItems = NO;
    menu.delegate = self;
    _summary = [menu addItemWithTitle:@"" action:nil keyEquivalent:@""];
    _summary.enabled = NO;
    [menu addItem:noteItem(@"屏幕仍按系统设置自动熄灭")];
    [menu addItem:noteItem(@"按电源键仍可能让系统睡眠")];
    [menu addItem:NSMenuItem.separatorItem];
    _ac = [menu addItemWithTitle:@"接电时阻止自动睡眠" action:@selector(toggleAC:) keyEquivalent:@""];
    _ac.target = self;
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"使用电池时"]];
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

- (void)toggleAC:(NSMenuItem *)sender {
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    [prefs setBool:![prefs boolForKey:ACEnabled] forKey:ACEnabled];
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
    BOOL ac = [NSUserDefaults.standardUserDefaults boolForKey:ACEnabled];
    BOOL want = _powerEvents && ((supply == Adapter && ac) || (supply == Battery && _minutes != 0));
    // Only hold our own idle-system assertion. Explicit sleep and display sleep remain available.
    if (want && !_assertion) {
        IOPMAssertionID token = kIOPMNullAssertionID;
        IOReturn result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep,
            kIOPMAssertionLevelOn, CFSTR("Sheng Awake"), &token);
        if (result == kIOReturnSuccess) _assertion = token;
        else NSLog(@"Cannot prevent idle sleep: 0x%x", result);
    } else if (!want && _assertion) {
        if (IOPMAssertionRelease(_assertion) == kIOReturnSuccess) _assertion = kIOPMNullAssertionID;
    }
    _ac.state = ac ? NSControlStateValueOn : NSControlStateValueOff;
    for (NSMenuItem *item in _choices) {
        item.state = item.tag == _minutes ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSString *power = supply == Adapter ? @"已接电" : @"使用电池";
    NSString *mode = _assertion ? @"阻止自动睡眠" : @"允许自动睡眠";
    if (_deadline) {
        NSString *end = [NSDateFormatter localizedStringFromDate:_deadline dateStyle:NSDateFormatterNoStyle
                                                         timeStyle:NSDateFormatterShortStyle];
        mode = [mode stringByAppendingFormat:@" · 电池定时至 %@", end];
    }
    NSString *title = [NSString stringWithFormat:@"%@ · %@", power, mode];
    if (!_powerEvents || supply == Unknown) title = @"无法获取电源状态";
    else if (want != (_assertion != 0)) title = @"无法切换防睡眠状态";
    _summary.title = title;
    _summary.attributedTitle = styledMenuText(title, [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightMedium]);
    _status.button.toolTip = title;
    _status.button.image = [NSImage imageWithSystemSymbolName:_assertion ? @"cup.and.saucer.fill" : @"cup.and.saucer"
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
    if (_assertion) IOPMAssertionRelease(_assertion);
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
