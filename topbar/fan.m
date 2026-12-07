// Spricht mit dem Lüfter-Helfer über /var/run/local.topbar.fan.sock.
// Volllast gilt, solange diese Verbindung offen ist: Beendet sich die App (auch durch einen
// Absturz), schließt das System den Socket und der Helfer stellt auf Automatik zurück.
#import "fan.h"
#import <Cocoa/Cocoa.h>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static NSString *const kSockPath = @"/var/run/local.topbar.fan.sock";
static int fd = -1;
static BOOL isMax;
static BOOL installing; // Passwortdialog ist offen – weitere Klicks ignorieren

static int connectHelper(void) {
    int s = socket(AF_UNIX, SOCK_STREAM, 0);
    if (s < 0) return -1;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); // kein Absturz, falls der Helfer weg ist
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
        close(fd); // Helfer wurde neu gestartet – einmal neu verbinden
        fd = -1;
    }
    return NO;
}

// Installiert den Helfer per macOS-Passwortdialog. Läuft in einem eigenen osascript-Prozess:
// Würde die App den Dialog selbst (NSAppleScript) zeigen, blockiert ihr Main-Thread, der Dialog
// bekommt keinen Tastaturfokus und die sichere Eingabe sperrt alle Tastatureingaben.
static void installHelper(void (^done)(BOOL ok)) {
    NSString *res = NSBundle.mainBundle.resourcePath;
    NSString *src = [NSString stringWithFormat:
        @"tell me to activate\n"
        @"do shell script \"/bin/sh \" & quoted form of \"%@/install-fanhelper.sh\" & \" \" & "
        @"quoted form of \"%@/fanhelper\" with administrator privileges with prompt "
        @"\"Für die Lüftersteuerung (Auto/Max) wird einmalig ein kleiner Hilfsdienst installiert.\"",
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
        NSLog(@"osascript nicht startbar: %@", err);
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
    // Helfer fehlt: installieren (Passwortdialog), dann kurz auf den Socket warten.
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
            retry = nil; // Zyklus Block ↔ Variable auflösen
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
