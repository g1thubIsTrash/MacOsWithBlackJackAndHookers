// Battery levels of connected devices (mouse, keyboard, trackpad, headphones …).
//
// Two sources, no process spawning:
// - IOKit: HID devices that report “BatteryPercent” (Apple mice, keyboards, trackpads, and other
//   Bluetooth HID devices that macOS knows the battery of). Needs no permission.
// - IOBluetooth: connected Bluetooth devices with battery values (AirPods & co.: left, right,
//   case). The methods are not public API, so each is only called if the device answers to it.
//   macOS asks once for Bluetooth access (NSBluetoothAlwaysUsageDescription).
// Read only when needed: when the energy menu opens, and every 5 minutes while the low-battery
// notification is on.
#import "devices.h"
#import <IOKit/IOKitLib.h>
#import <IOBluetooth/IOBluetooth.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/message.h>

NSString *const kDevBatteriesKey = @"menu.deviceBatteries"; // off | all | below (default all)
NSString *const kDevBelowKey = @"menu.deviceBatteryBelow";  // percent, default 20
NSString *const kDevNotifyKey = @"menu.deviceBatteryNotify"; // BOOL, default off
NSString *const kDevNagKey = @"menu.deviceBatteryNag";       // BOOL, default off: every 5 minutes

@implementation TBDevice
@end

int devices_threshold(void) {
    NSInteger v = [NSUserDefaults.standardUserDefaults integerForKey:kDevBelowKey];
    return v >= 1 && v <= 99 ? (int)v : 20;
}

static NSString *normalized(NSString *name) { return name.lowercaseString; }

static void readHID(NSMutableDictionary<NSString *, TBDevice *> *out) {
    io_iterator_t it = 0;
    // HID services of Bluetooth/USB devices; the battery is a property of the service.
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &it) != KERN_SUCCESS) return;
    io_object_t s;
    while ((s = IOIteratorNext(it))) {
        CFTypeRef pct = IORegistryEntrySearchCFProperty(s, kIOServicePlane, CFSTR("BatteryPercent"), kCFAllocatorDefault,
                                                        kIORegistryIterateRecursively);
        CFTypeRef name = pct ? IORegistryEntryCreateCFProperty(s, CFSTR("Product"), kCFAllocatorDefault, 0) : NULL;
        if (pct && name && CFGetTypeID(pct) == CFNumberGetTypeID() && CFGetTypeID(name) == CFStringGetTypeID()) {
            int p = [(__bridge NSNumber *)pct intValue];
            NSString *n = (__bridge NSString *)name;
            if (p > 0 && p <= 100 && !out[normalized(n)]) {
                TBDevice *d = [TBDevice new];
                d.name = n;
                d.percent = p;
                d.detail = [NSString stringWithFormat:@"%d %%", p];
                out[normalized(n)] = d;
            }
        }
        if (pct) CFRelease(pct);
        if (name) CFRelease(name);
        IOObjectRelease(s);
    }
    IOObjectRelease(it);
}

static int battery(IOBluetoothDevice *dev, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    if (![dev respondsToSelector:sel]) return 0;
    int v = ((unsigned char (*)(id, SEL))objc_msgSend)(dev, sel);
    return v > 0 && v <= 100 ? v : 0;
}

static void readBluetooth(NSMutableDictionary<NSString *, TBDevice *> *out) {
    for (IOBluetoothDevice *dev in IOBluetoothDevice.pairedDevices) {
        if (!dev.isConnected || !dev.name.length) continue;
        int single = battery(dev, @"batteryPercentSingle"), left = battery(dev, @"batteryPercentLeft"),
            right = battery(dev, @"batteryPercentRight"), box = battery(dev, @"batteryPercentCase"),
            combined = battery(dev, @"batteryPercentCombined");
        NSMutableArray *parts = [NSMutableArray array];
        int low = 101;
        if (left) { [parts addObject:[NSString stringWithFormat:@"L %d %%", left]]; low = MIN(low, left); }
        if (right) { [parts addObject:[NSString stringWithFormat:@"R %d %%", right]]; low = MIN(low, right); }
        if (box) [parts addObject:[NSString stringWithFormat:@"Case %d %%", box]]; // the case doesn't count as low
        int main = single ?: combined;
        if (!parts.count && main) {
            [parts addObject:[NSString stringWithFormat:@"%d %%", main]];
            low = main;
        }
        if (low > 100 && box) low = box; // only the case is known
        if (!parts.count || low > 100) continue;
        TBDevice *d = [TBDevice new];
        d.name = dev.name;
        d.percent = low;
        d.detail = [parts componentsJoinedByString:@" · "];
        out[normalized(dev.name)] = d; // more detailed than the HID entry of the same device
    }
}

NSArray<TBDevice *> *devices_read(void) {
    NSMutableDictionary<NSString *, TBDevice *> *all = [NSMutableDictionary dictionary];
    readHID(all);
    readBluetooth(all);
    return [all.allValues sortedArrayUsingComparator:^NSComparisonResult(TBDevice *a, TBDevice *b) {
      if (a.percent != b.percent) return a.percent < b.percent ? NSOrderedAscending : NSOrderedDescending;
      return [a.name localizedCaseInsensitiveCompare:b.name];
    }];
}

// ---------- Low-battery notification ----------

static NSTimer *checkTimer;
static NSMutableSet<NSString *> *warned; // devices already notified; again once they were charged
// Nag mode: every check notifies again while a device is below the limit (same identifier, so the
// new notification replaces the old one instead of piling up).

static void check(void) {
    if (!NSBundle.mainBundle.bundleIdentifier) return;
    int below = devices_threshold();
    if (!warned) warned = [NSMutableSet set];
    for (TBDevice *d in devices_read()) {
        NSString *key = normalized(d.name);
        if (d.percent >= below + 5) [warned removeObject:key]; // charged: warn again next time
        BOOL nag = [NSUserDefaults.standardUserDefaults boolForKey:kDevNagKey];
        if (d.percent >= below || (!nag && [warned containsObject:key])) continue;
        [warned addObject:key];
        UNMutableNotificationContent *c = [UNMutableNotificationContent new];
        c.title = [NSString stringWithFormat:@"%@: battery low", d.name];
        c.body = [NSString stringWithFormat:@"%@ – below %d %%", d.detail, below];
        UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[@"battery." stringByAppendingString:key]
                                                                          content:c
                                                                          trigger:nil];
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                              completionHandler:^(BOOL granted, NSError *err) {
                                if (granted) [center addNotificationRequest:req withCompletionHandler:nil];
                              }];
    }
}

void devices_update_notify(void) {
    BOOL on = [NSUserDefaults.standardUserDefaults boolForKey:kDevNotifyKey];
    if (!on) {
        [checkTimer invalidate];
        checkTimer = nil;
        return;
    }
    if (checkTimer) return;
    checkTimer = [NSTimer timerWithTimeInterval:300 repeats:YES block:^(NSTimer *t) { check(); }];
    checkTimer.tolerance = 60;
    [NSRunLoop.mainRunLoop addTimer:checkTimer forMode:NSRunLoopCommonModes];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ check(); });
}
