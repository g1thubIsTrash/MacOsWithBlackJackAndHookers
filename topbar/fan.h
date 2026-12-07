// Fan control via the root helper (fanhelper/). Objective-C only, main thread.
#pragma once
#import <Foundation/Foundation.h>

BOOL fan_is_max(void);
// Switches between automatic and full speed. If the helper is missing, it is installed after
// asking (macOS password dialog). done(ok) is called on the main thread.
void fan_set_max(BOOL on, void (^done)(BOOL ok));
