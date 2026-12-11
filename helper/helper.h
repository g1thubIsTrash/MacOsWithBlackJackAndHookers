// Connection to the root helper (fanhelper/fanhelper.c) via /var/run/local.topbar.fan.sock.
// Objective-C only, main thread.
#pragma once
#import <Foundation/Foundation.h>

#define HELPER_VERSION 2      // protocol version this app needs (2: wake events; 3 and 4 are fine too)
#define HELPER_WAKE_VERSION 2 // wake events exist since 2

// Sends a command line ("max\n") on *fd, connecting first if needed and reconnecting once
// if the helper was restarted. NO if the helper isn't running.
BOOL helper_send(int *fd, const char *line);
// Closes *fd (ends everything this connection requested) and sets it to -1.
void helper_close(int *fd);
// Protocol version of the running helper: 0 = not running, 1 = old helper without wake events.
int helper_version(void);
// Installs or updates the helper via the macOS password dialog (reason = text in the dialog).
// done(ok) runs on the main thread once the helper answers – or with NO after cancelling/timeout.
void helper_install(NSString *reason, void (^done)(BOOL ok));
