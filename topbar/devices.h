// Battery levels of connected devices (devices.m). Main thread.
#pragma once
#import <Cocoa/Cocoa.h>

@interface TBDevice : NSObject
@property(copy) NSString *name;
@property int percent;          // lowest relevant level (headphones: the lower earbud)
@property(copy) NSString *detail; // “45 %” or “L 80 % · R 75 % · Case 40 %”
@end

extern NSString *const kDevBatteriesKey; // off | all | below
extern NSString *const kDevBelowKey;     // percent
extern NSString *const kDevNotifyKey;    // BOOL
extern NSString *const kDevNagKey;       // BOOL: notify on every check, not only once

NSArray<TBDevice *> *devices_read(void); // lowest battery first
int devices_threshold(void);             // “below X %”, default 20
void devices_update_notify(void);        // starts/stops the low-battery check (every 5 min)
