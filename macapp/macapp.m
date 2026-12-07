#import <Cocoa/Cocoa.h>
#include "macapp.h"

void app_init(void) {
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory; // no Dock icon
}

void app_run(void) { [NSApp run]; }
