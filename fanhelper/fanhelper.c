// Root helper (LaunchDaemon local.topbar.fanhelper) for what only root may do:
//   - fans: automatic (macOS controls them) or maximum speed (SMC keys)
//   - wake events: wake the Mac from sleep at a given time (timer/alarm)
//
// Protocol over the Unix socket /var/run/local.topbar.fan.sock, one command per line:
//   "max"        → this connection requests full speed
//   "auto"       → this connection requests automatic
//   "status"     → reply "max" or "auto"
//   "version"    → reply the protocol version ("3"); version 1 doesn't answer
//   "wake <t>"   → wake the Mac at Unix time t (seconds)
//   "clear"      → cancel all wake events of this connection
//   "hold 1|0"   → keep the Mac awake even with the lid closed (alarm ringing after a wake event);
//                  macOS otherwise puts it straight back to sleep without sound
// Full speed, wake events and holds apply only while their connection is open. If the app quits or
// crashes, the connection closes: the fans switch back to automatic, wake events are cancelled.
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <stdlib.h>
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <syslog.h>
#include <time.h>
#include <unistd.h>

#define SOCK_PATH "/var/run/local.topbar.fan.sock"
#define MAX_CLIENTS 8
#define MAX_WAKES 16 // per connection
#define PROTOCOL_VERSION "3"

typedef struct { unsigned char major, minor, build, reserved; unsigned short release; } smc_vers_t;
typedef struct { unsigned short version, length; unsigned int cpu, gpu, mem; } smc_plimit_t;
typedef struct { unsigned int dataSize, dataType; unsigned char attr; } smc_keyinfo_t;
typedef struct {
    unsigned int key;
    smc_vers_t vers;
    smc_plimit_t plimit;
    smc_keyinfo_t keyInfo;
    unsigned char result, status, data8;
    unsigned int data32;
    unsigned char bytes[32];
} smc_data_t;

static io_connect_t conn;

static unsigned fourcc(const char *s) {
    return ((unsigned)s[0] << 24) | ((unsigned)s[1] << 16) | ((unsigned)s[2] << 8) | (unsigned)s[3];
}

static int smcCall(smc_data_t *in, smc_data_t *out) {
    size_t sz = sizeof *out;
    return IOConnectCallStructMethod(conn, 2, in, sizeof *in, out, &sz) == KERN_SUCCESS && out->result == 0;
}

static int keyInfo(const char *key, smc_keyinfo_t *info) {
    smc_data_t in = {0}, out = {0};
    in.key = fourcc(key);
    in.data8 = 9;
    if (!smcCall(&in, &out)) return 0;
    *info = out.keyInfo;
    return 1;
}

static int readKey(const char *key, unsigned char *bytes, unsigned *size) {
    smc_keyinfo_t info;
    if (!keyInfo(key, &info)) return 0;
    smc_data_t in = {0}, out = {0};
    in.key = fourcc(key);
    in.keyInfo.dataSize = info.dataSize;
    in.data8 = 5;
    if (info.dataSize > sizeof out.bytes || !smcCall(&in, &out)) return 0;
    memcpy(bytes, out.bytes, info.dataSize);
    *size = info.dataSize;
    return 1;
}

static int writeKey(const char *key, const void *bytes, unsigned size) {
    smc_keyinfo_t info;
    if (!keyInfo(key, &info) || info.dataSize != size) return 0;
    smc_data_t in = {0}, out = {0};
    in.key = fourcc(key);
    in.keyInfo.dataSize = size;
    in.data8 = 6; // WRITE_BYTES
    memcpy(in.bytes, bytes, size);
    return smcCall(&in, &out);
}

static float readFloat(const char *key) {
    unsigned char b[32];
    unsigned size;
    float f;
    if (!readKey(key, b, &size) || size != 4) return NAN;
    memcpy(&f, b, 4);
    return f;
}

static int fanCount(void) {
    unsigned char b[32];
    unsigned size;
    if (!readKey("FNum", b, &size) || size < 1) return 0;
    return b[0] > 4 ? 4 : b[0];
}

static int fansAreMax;

// Checks whether all fans are in manual mode at maximum.
static int maxApplied(void) {
    int n = fanCount();
    for (int i = 0; i < n; i++) {
        char k[5];
        unsigned char b[32];
        unsigned size;
        snprintf(k, sizeof k, "F%dMd", i);
        if (!readKey(k, b, &size) || b[0] != 1) return 0;
        snprintf(k, sizeof k, "F%dMx", i);
        float mx = readFloat(k);
        snprintf(k, sizeof k, "F%dTg", i);
        if (!(fabsf(readFloat(k) - mx) < 1)) return 0;
    }
    return n > 0;
}

static void applyMax(void) {
    unsigned char one = 1;
    // Apple Silicon: “Ftst” unlocks manual mode (required on some models).
    writeKey("Ftst", &one, 1);
    int n = fanCount();
    for (int i = 0; i < n; i++) {
        char k[5];
        snprintf(k, sizeof k, "F%dMd", i);
        writeKey(k, &one, 1);
        snprintf(k, sizeof k, "F%dMx", i);
        float mx = readFloat(k);
        if (isnan(mx) || mx <= 0) continue;
        snprintf(k, sizeof k, "F%dTg", i);
        writeKey(k, &mx, 4);
    }
}

static void applyAuto(void) {
    unsigned char zero = 0;
    int n = fanCount();
    for (int i = 0; i < n; i++) {
        char k[5];
        snprintf(k, sizeof k, "F%dMd", i);
        writeKey(k, &zero, 1);
    }
    writeKey("Ftst", &zero, 1);
}

static void setMax(int on) {
    if (on == fansAreMax) return;
    fansAreMax = on;
    syslog(LOG_NOTICE, "Fans: %s", on ? "maximum" : "automatic");
    if (on) applyMax();
    else applyAuto();
}

// ---------- Wake events ----------

static const CFStringRef kWakeID = CFSTR("local.topbar.timer");
static double wakes[MAX_CLIENTS][MAX_WAKES]; // Unix times, 0 = free

static void scheduleWake(int client, double t) {
    if (t <= (double)time(NULL)) return;
    for (int k = 0; k < MAX_WAKES; k++)
        if (wakes[client][k] == t) return; // already scheduled
    for (int k = 0; k < MAX_WAKES; k++)
        if (wakes[client][k] == 0) {
            CFDateRef d = CFDateCreate(NULL, t - kCFAbsoluteTimeIntervalSince1970);
            IOReturn r = IOPMSchedulePowerEvent(d, kWakeID, CFSTR(kIOPMAutoWake));
            CFRelease(d);
            if (r == kIOReturnSuccess) wakes[client][k] = t;
            else syslog(LOG_ERR, "Wake event: error 0x%x", r);
            return;
        }
}

static void clearWakes(int client) {
    for (int k = 0; k < MAX_WAKES; k++)
        if (wakes[client][k] != 0) {
            CFDateRef d = CFDateCreate(NULL, wakes[client][k] - kCFAbsoluteTimeIntervalSince1970);
            IOPMCancelScheduledPowerEvent(d, kWakeID, CFSTR(kIOPMAutoWake));
            CFRelease(d);
            wakes[client][k] = 0;
        }
}

// ---------- Hold awake (lid closed) ----------

// Private but stable IOKit API, the same call as `pmset disablesleep 1`.
extern IOReturn IOPMSetSystemPowerSetting(CFStringRef key, CFTypeRef value);
#define kSleepDisabledKey "SleepDisabled"

static int holds[MAX_CLIENTS];
static int holding;

static void applyHold(void) {
    int any = 0;
    for (int i = 0; i < MAX_CLIENTS; i++) any |= holds[i];
    if (any == holding) return;
    IOReturn r = IOPMSetSystemPowerSetting(CFSTR(kSleepDisabledKey), any ? kCFBooleanTrue : kCFBooleanFalse);
    if (r == kIOReturnSuccess) holding = any;
    else syslog(LOG_ERR, "Hold awake: error 0x%x", r);
}

static volatile sig_atomic_t stop;
static void onSignal(int sig) { (void)sig; stop = 1; }

int main(void) {
    openlog("local.topbar.fanhelper", LOG_PID, LOG_DAEMON);
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!svc || IOServiceOpen(svc, mach_task_self(), 0, &conn) != KERN_SUCCESS) {
        syslog(LOG_ERR, "AppleSMC not available");
        return 1;
    }
    IOObjectRelease(svc);
    applyAuto(); // clean start in case a previous run was aborted
    holding = 1;
    applyHold(); // never leave sleep disabled from an aborted run

    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, onSignal);
    signal(SIGINT, onSignal);
    siginterrupt(SIGTERM, 1);

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    strlcpy(addr.sun_path, SOCK_PATH, sizeof addr.sun_path);
    unlink(SOCK_PATH);
    if (lfd < 0 || bind(lfd, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(lfd, 4) != 0) {
        syslog(LOG_ERR, "Socket: %s", strerror(errno));
        return 1;
    }
    chmod(SOCK_PATH, 0666); // any local user may connect – only fans and wake events, nothing else

    int fds[MAX_CLIENTS], wantMax[MAX_CLIENTS];
    for (int i = 0; i < MAX_CLIENTS; i++) fds[i] = -1, wantMax[i] = 0;

    while (!stop) {
        struct pollfd p[MAX_CLIENTS + 1];
        int idx[MAX_CLIENTS + 1], n = 0;
        p[n] = (struct pollfd){lfd, POLLIN, 0};
        idx[n++] = -1;
        for (int i = 0; i < MAX_CLIENTS; i++)
            if (fds[i] >= 0) {
                p[n] = (struct pollfd){fds[i], POLLIN, 0};
                idx[n++] = i;
            }
        // At full speed, check every second whether the firmware has reset the mode.
        int r = poll(p, n, fansAreMax ? 1000 : -1);
        if (r < 0 && errno != EINTR) break;

        for (int j = 0; r > 0 && j < n; j++) {
            if (!p[j].revents) continue;
            if (idx[j] < 0) {
                int c = accept(lfd, NULL, NULL);
                if (c < 0) continue;
                int placed = 0;
                for (int i = 0; i < MAX_CLIENTS && !placed; i++)
                    if (fds[i] < 0) fds[i] = c, wantMax[i] = 0, placed = 1;
                if (!placed) close(c);
                continue;
            }
            int i = idx[j];
            char buf[256];
            ssize_t len = read(fds[i], buf, sizeof buf - 1);
            if (len <= 0) {
                clearWakes(i);
                holds[i] = 0;
                close(fds[i]);
                fds[i] = -1;
                wantMax[i] = 0;
                continue;
            }
            buf[len] = 0;
            for (char *line = strtok(buf, "\r\n"); line; line = strtok(NULL, "\r\n")) {
                if (!strcmp(line, "max")) wantMax[i] = 1;
                else if (!strcmp(line, "auto")) wantMax[i] = 0;
                else if (!strcmp(line, "status")) {
                    const char *s = fansAreMax ? "max\n" : "auto\n";
                    write(fds[i], s, strlen(s));
                } else if (!strcmp(line, "version")) {
                    write(fds[i], PROTOCOL_VERSION "\n", strlen(PROTOCOL_VERSION) + 1);
                } else if (!strncmp(line, "wake ", 5)) {
                    scheduleWake(i, strtod(line + 5, NULL));
                } else if (!strcmp(line, "clear")) {
                    clearWakes(i);
                } else if (!strncmp(line, "hold ", 5)) {
                    holds[i] = line[5] == '1';
                }
            }
        }

        int any = 0;
        for (int i = 0; i < MAX_CLIENTS; i++) any |= fds[i] >= 0 && wantMax[i];
        setMax(any);
        applyHold();
        if (fansAreMax && !maxApplied()) applyMax();
    }

    for (int i = 0; i < MAX_CLIENTS; i++) clearWakes(i), holds[i] = 0;
    applyHold();
    applyAuto();
    unlink(SOCK_PATH);
    return 0;
}
