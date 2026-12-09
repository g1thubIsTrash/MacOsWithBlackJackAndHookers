// Fan control via the root helper (see helper/helper.h).
// Full speed applies as long as this connection is open: if the app quits (including a
// crash), the system closes the socket and the helper switches back to automatic.
#import "fan.h"
#import "../helper/helper.h"

static int fd = -1;
static BOOL isMax;

BOOL fan_is_max(void) { return isMax; }

void fan_set_max(BOOL on, void (^done)(BOOL ok)) {
    if (!on) {
        helper_close(&fd); // closing the connection already means “automatic”
        isMax = NO;
        if (done) done(YES);
        return;
    }
    if (helper_send(&fd, "max\n")) {
        isMax = YES;
        if (done) done(YES);
        return;
    }
    // Helper missing: install it (password dialog).
    helper_install(@"Fan control (Auto/Max) requires a small helper service to be installed once.", ^(BOOL installed) {
      isMax = installed && helper_send(&fd, "max\n");
      if (done) done(isMax);
    });
}
