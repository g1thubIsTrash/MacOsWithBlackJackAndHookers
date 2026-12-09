#import "helper.h"
#import <Cocoa/Cocoa.h>

#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static const char *kSockPath = "/var/run/local.topbar.fan.sock";
static BOOL installing; // password dialog is open

static int connectHelper(void) {
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) return -1;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); // no crash if the helper is gone
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    strlcpy(addr.sun_path, kSockPath, sizeof addr.sun_path);
    if (connect(s, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(s);
        return -1;
    }
    return s;
}

BOOL helper_send(int *fd, const char *line) {
    size_t len = strlen(line);
    for (int attempt = 0; attempt < 2; attempt++) {
        if (*fd < 0) *fd = connectHelper();
        if (*fd < 0) return NO;
        if (write(*fd, line, len) == (ssize_t)len) return YES;
        helper_close(fd); // helper was restarted – reconnect once
    }
    return NO;
}

void helper_close(int *fd) {
    if (*fd >= 0) close(*fd);
    *fd = -1;
}

int helper_version(void) {
    int fd = -1;
    if (!helper_send(&fd, "version\n")) return 0;
    // Version 1 ignores the command: no answer within 300 ms = old helper.
    struct pollfd p = {fd, POLLIN, 0};
    int v = 1;
    if (poll(&p, 1, 300) == 1) {
        char buf[16] = {0};
        if (read(fd, buf, sizeof buf - 1) > 0) v = MAX(atoi(buf), 1);
    }
    helper_close(&fd);
    return v;
}

// Runs in a separate osascript process: if the app showed the dialog itself (NSAppleScript),
// its main thread would block, the dialog wouldn't get keyboard focus and secure input would
// lock out all keyboard input.
void helper_install(NSString *reason, void (^done)(BOOL ok)) {
    if (installing) {
        done(NO);
        return;
    }
    installing = YES;
    NSString *res = NSBundle.mainBundle.resourcePath;
    NSString *prompt = [reason stringByReplacingOccurrencesOfString:@"\"" withString:@"'"];
    NSString *src = [NSString stringWithFormat:
        @"tell me to activate\n"
        @"do shell script \"/bin/sh \" & quoted form of \"%@/install-fanhelper.sh\" & \" \" & "
        @"quoted form of \"%@/fanhelper\" with administrator privileges with prompt \"%@\"",
        res, res, prompt];
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[ @"-e", src ];
    task.terminationHandler = ^(NSTask *t) {
      BOOL ok = t.terminationStatus == 0;
      dispatch_async(dispatch_get_main_queue(), ^{
        installing = NO;
        if (!ok) {
            done(NO);
            return;
        }
        // Wait up to 3 s for the new helper to answer.
        __block int tries = 0;
        __block void (^check)(void);
        void (^attempt)(void) = ^{
          if (helper_version() >= HELPER_VERSION) {
              check = nil; // break the block ↔ variable cycle
              done(YES);
          } else if (++tries < 15) {
              dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), check);
          } else {
              check = nil;
              done(NO);
          }
        };
        check = attempt;
        attempt();
      });
    };
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        NSLog(@"Could not launch osascript: %@", err);
        installing = NO;
        done(NO);
    }
}
