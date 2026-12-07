// Talks to the fan helper via /var/run/local.topbar.fan.sock.
// Full speed applies as long as this connection is open: if the app quits (including a
// crash), the system closes the socket and the helper switches back to automatic.
#import "fan.h"
#import <Cocoa/Cocoa.h>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static NSString *const kSockPath = @"/var/run/local.topbar.fan.sock";
static int fd = -1;
static BOOL isMax;
static BOOL installing; // password dialog is open – ignore further clicks

static int connectHelper(void) {
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) return -1;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); // no crash if the helper is gone
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    strlcpy(addr.sun_path, kSockPath.fileSystemRepresentation, sizeof addr.sun_path);
    if (connect(s, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(s);
        return -1;
    }
    return s;
}

static BOOL send_line(const char *line) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (fd < 0) fd = connectHelper();
        if (fd < 0) return NO;
        if (write(fd, line, strlen(line)) == (ssize_t)strlen(line)) return YES;
        close(fd); // helper was restarted – reconnect once
        fd = -1;
    }
    return NO;
}

// Installs the helper via the macOS password dialog. Runs in a separate osascript process:
// if the app showed the dialog itself (NSAppleScript), its main thread would block, the dialog
// wouldn't get keyboard focus and secure input would lock out all keyboard input.
static void installHelper(void (^done)(BOOL ok)) {
    NSString *res = NSBundle.mainBundle.resourcePath;
    NSString *src = [NSString stringWithFormat:
        @"tell me to activate\n"
        @"do shell script \"/bin/sh \" & quoted form of \"%@/install-fanhelper.sh\" & \" \" & "
        @"quoted form of \"%@/fanhelper\" with administrator privileges with prompt "
        @"\"Fan control (Auto/Max) requires a small helper service to be installed once.\"",
        res, res];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[ @"-e", src ];
    task.terminationHandler = ^(NSTask *t) {
      BOOL ok = t.terminationStatus == 0;
      dispatch_async(dispatch_get_main_queue(), ^{ done(ok); });
    };
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        NSLog(@"Could not launch osascript: %@", err);
        done(NO);
    }
}

BOOL fan_is_max(void) { return isMax; }

void fan_set_max(BOOL on, void (^done)(BOOL ok)) {
    if (!on) {
        send_line("auto\n");
        if (fd >= 0) close(fd);
        fd = -1;
        isMax = NO;
        if (done) done(YES);
        return;
    }
    if (send_line("max\n")) {
        isMax = YES;
        if (done) done(YES);
        return;
    }
    // Helper missing: install it (password dialog), then wait briefly for the socket.
    if (installing) {
        if (done) done(NO);
        return;
    }
    installing = YES;
    installHelper(^(BOOL installed) {
      installing = NO;
      if (!installed) {
          if (done) done(NO);
          return;
      }
      __block int tries = 0;
      __block void (^retry)(void);
      void (^attempt)(void) = ^{
        if (send_line("max\n")) {
            isMax = YES;
            retry = nil; // break the block ↔ variable cycle
            if (done) done(YES);
        } else if (++tries < 15) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), retry);
        } else {
            retry = nil;
            if (done) done(NO);
        }
      };
      retry = attempt;
      attempt();
    });
}
