// Energy and memory per app – without root, without helper processes.
//
// Energy per app = CPU share + GPU share:
//   CPU: ri_energy_nj from proc_pid_rusage (the kernel's energy estimate per process, per core type and clock)
//   GPU: measured GPU energy (IOReport “Energy Model”) split by GPU time per process
//        (AppUsage/accumulatedGPUTime of the AGXDeviceUserClient entries in the IORegistry).
// Memory = sum of ri_phys_footprint (the same number as “Memory” in Activity Monitor).
// Processes of other users (root) return no rusage values; their GPU share is still counted.
//
// Energy over a time window (Advanced Settings, default 1 min): the counters are cumulative, so
// the share of the last x minutes is the difference to a snapshot taken x minutes ago. Snapshots
// are kept every 10 s while the power display is shown (procs_record) – the menu shows a full
// window right away. macOS keeps no per-app energy history that an app could read without root.
#import "procs.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <IOKit/IOKitLib.h>

#include <libproc.h>
#include <math.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>

// Private but stable (Activity Monitor uses it too): which app a process belongs to.
extern int responsibility_get_pid_responsible_for_pid(pid_t pid);

// IOReport (libIOReport, private; also used by macmon/asitop) – energy counters for CPU, GPU, DRAM, etc.
typedef struct IOReportSubscriptionRef *IOReportSubscriptionRef;
extern CFDictionaryRef IOReportCopyChannelsInGroup(CFStringRef group, CFStringRef subgroup, uint64_t, uint64_t, uint64_t);
extern IOReportSubscriptionRef IOReportCreateSubscription(void *, CFMutableDictionaryRef channels,
                                                          CFMutableDictionaryRef *subbed, uint64_t, CFTypeRef);
extern CFDictionaryRef IOReportCreateSamples(IOReportSubscriptionRef, CFMutableDictionaryRef subbed, CFTypeRef);
extern int64_t IOReportSimpleGetIntegerValue(CFDictionaryRef channel, int32_t);
extern CFStringRef IOReportChannelGetChannelName(CFDictionaryRef channel);
extern CFStringRef IOReportChannelGetUnitLabel(CFDictionaryRef channel);

@implementation TBProc
@end

static NSArray<TBProc *> *topOf(NSArray<TBProc *> *groups, TBProcSort sort, NSUInteger n);

@implementation TBProcSample {
    NSArray<TBProc *> *_groups;
    BOOL _energyReady;
    double _span;
}
- (instancetype)initWithGroups:(NSArray<TBProc *> *)groups energyReady:(BOOL)ready span:(double)span {
    if ((self = [super init])) {
        _groups = groups;
        _energyReady = ready;
        _span = span;
    }
    return self;
}
- (double)span { return _span; }
- (NSArray<TBProc *> *)groups { return _groups; }
- (BOOL)energyReady { return _energyReady; }
- (double)totalWatts {
    double w = 0;
    for (TBProc *g in _groups) w += g.watts;
    return w;
}
- (double)totalMemory {
    double b = 0;
    for (TBProc *g in _groups) b += g.memoryBytes;
    return b;
}
- (NSArray<TBProc *> *)top:(TBProcSort)sort count:(NSUInteger)n {
    return topOf(_groups, sort, n);
}
@end

typedef struct {
    pid_t pid;
    uint64_t start;  // ri_proc_start_abstime – detects reused PIDs
    uint64_t energy; // ri_energy_nj
} sample_t;

// All counters at one moment (sorted by pid).
@interface TBSnap : NSObject {
  @public
    sample_t *samples;
    int count;
    uint64_t time; // CLOCK_UPTIME_RAW, ns
}
@property(strong) NSDictionary<NSNumber *, NSNumber *> *gpuTime; // pid → accumulatedGPUTime (ns)
@property(strong) NSDictionary<NSNumber *, NSString *> *gpuNames;
@property double gpuEnergy;                                      // joules, counter value; < 0 = none
@property(strong) NSDictionary<NSNumber *, NSNumber *> *footprint; // pid → bytes (current snapshot only)
@end
@implementation TBSnap
- (void)dealloc { free(samples); }
@end

static NSMutableArray<TBSnap *> *history; // oldest first, every historyStep()
// Every 10 s; for long windows at most 60 snapshots (60 min: every minute), so the history stays
// small – the baseline is then up to half a step off, under 1 % of the window.
double procs_history_step(double window) { return MAX(10, window / 60); }
static NSMutableDictionary<NSString *, NSImage *> *iconCache;

// ---------- GPU ----------

static IOReportSubscriptionRef gpuSub;
static CFMutableDictionaryRef gpuSubbed;

// GPU energy counter value in joules (< 0 = not available).
static double gpuEnergyJoules(void) {
    static int state; // 0 = not opened, 1 = ok, -1 = missing
    if (state == 0) {
        state = -1;
        CFDictionaryRef ch = IOReportCopyChannelsInGroup(CFSTR("Energy Model"), NULL, 0, 0, 0);
        if (ch) {
            CFMutableDictionaryRef m = CFDictionaryCreateMutableCopy(NULL, 0, ch);
            gpuSub = IOReportCreateSubscription(NULL, m, &gpuSubbed, 0, NULL);
            CFRelease(m);
            CFRelease(ch);
            if (gpuSub) state = 1;
        }
    }
    if (state != 1) return -1;
    CFDictionaryRef sample = IOReportCreateSamples(gpuSub, gpuSubbed, NULL);
    if (!sample) return -1;
    double joules = -1;
    for (id c in ((__bridge NSDictionary *)sample)[@"IOReportChannels"]) {
        CFDictionaryRef ch = (__bridge CFDictionaryRef)c;
        if (![(__bridge NSString *)IOReportChannelGetChannelName(ch) isEqualToString:@"GPU Energy"]) continue;
        NSString *unit = (__bridge NSString *)IOReportChannelGetUnitLabel(ch);
        double scale = [unit isEqualToString:@"nJ"] ? 1e-9 : [unit isEqualToString:@"uJ"] ? 1e-6 : 1e-3;
        joules = IOReportSimpleGetIntegerValue(ch, 0) * scale;
        break;
    }
    CFRelease(sample);
    return joules;
}

// GPU time per process: every Metal client has an AGXDeviceUserClient under the IOAccelerator.
static NSDictionary<NSNumber *, NSNumber *> *gpuTimes(NSMutableDictionary<NSNumber *, NSString *> *names) {
    NSMutableDictionary *times = [NSMutableDictionary dictionary];
    io_iterator_t accs;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accs) != KERN_SUCCESS)
        return times;
    io_object_t acc;
    while ((acc = IOIteratorNext(accs))) {
        io_iterator_t kids;
        if (IORegistryEntryGetChildIterator(acc, kIOServicePlane, &kids) == KERN_SUCCESS) {
            io_object_t c;
            while ((c = IOIteratorNext(kids))) {
                CFTypeRef creator = IORegistryEntryCreateCFProperty(c, CFSTR("IOUserClientCreator"), NULL, 0);
                CFTypeRef usage = IORegistryEntryCreateCFProperty(c, CFSTR("AppUsage"), NULL, 0);
                int pid = 0;
                char name[64] = {0};
                if (creator && CFGetTypeID(creator) == CFStringGetTypeID() &&
                    sscanf([(__bridge NSString *)creator UTF8String], "pid %d, %63[^\n]", &pid, name) >= 1 && pid > 0 &&
                    usage && CFGetTypeID(usage) == CFArrayGetTypeID()) {
                    double t = 0;
                    for (NSDictionary *u in (__bridge NSArray *)usage)
                        if ([u isKindOfClass:NSDictionary.class]) t += [u[@"accumulatedGPUTime"] doubleValue];
                    times[@(pid)] = @([times[@(pid)] doubleValue] + t);
                    if (name[0]) names[@(pid)] = @(name);
                }
                if (creator) CFRelease(creator);
                if (usage) CFRelease(usage);
                IOObjectRelease(c);
            }
            IOObjectRelease(kids);
        }
        IOObjectRelease(acc);
    }
    IOObjectRelease(accs);
    return times;
}

static int cmpSample(const void *a, const void *b) {
    pid_t x = ((const sample_t *)a)->pid, y = ((const sample_t *)b)->pid;
    return (x > y) - (x < y);
}

static NSImage *iconFor(pid_t pid, NSRunningApplication *app) {
    if (app.icon) return app.icon;
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(pid, path, sizeof path) <= 0) return nil;
    NSString *p = @(path);
    // Programs inside a bundle get the bundle icon, everything else gets the Terminal icon.
    NSRange r = [p rangeOfString:@".app/"];
    NSString *key = r.location != NSNotFound ? [p substringToIndex:r.location + 4] : @"";
    if (!iconCache) iconCache = [NSMutableDictionary dictionary];
    NSImage *img = iconCache[key];
    if (!img) {
        img = key.length ? [NSWorkspace.sharedWorkspace iconForFile:key]
                         : [NSWorkspace.sharedWorkspace iconForContentType:UTTypeUnixExecutable];
        iconCache[key] = img;
    }
    return img;
}

static TBProc *groupFor(NSMutableDictionary<NSNumber *, TBProc *> *byApp, pid_t owner) {
    TBProc *g = byApp[@(owner)];
    if (!g) {
        g = [TBProc new];
        g.pid = owner;
        byApp[@(owner)] = g;
    }
    return g;
}

static pid_t ownerOf(pid_t pid) {
    pid_t owner = responsibility_get_pid_responsible_for_pid(pid);
    return owner > 0 ? owner : pid;
}

static TBSnap *takeSnap(BOOL withFootprint) {
    TBSnap *snap = [TBSnap new];
    snap.gpuEnergy = -1;
    int cap = proc_listallpids(NULL, 0) + 64;
    if (cap <= 64) return nil;
    pid_t *pids = malloc(sizeof(pid_t) * cap);
    int n = proc_listallpids(pids, sizeof(pid_t) * cap);
    if (n < 0) n = 0;
    snap->samples = malloc(sizeof(sample_t) * (n ? n : 1));
    NSMutableDictionary *foot = withFootprint ? [NSMutableDictionary dictionary] : nil;
    for (int i = 0; i < n; i++) {
        struct rusage_info_v6 ri;
        if (pids[i] <= 0 || proc_pid_rusage(pids[i], RUSAGE_INFO_V6, (rusage_info_t *)&ri) != 0) continue;
        snap->samples[snap->count++] = (sample_t){pids[i], ri.ri_proc_start_abstime, ri.ri_energy_nj};
        foot[@(pids[i])] = @(ri.ri_phys_footprint);
    }
    free(pids);
    qsort(snap->samples, snap->count, sizeof(sample_t), cmpSample);
    NSMutableDictionary<NSNumber *, NSString *> *names = [NSMutableDictionary dictionary];
    snap.gpuTime = gpuTimes(names);
    snap.gpuNames = names;
    snap.gpuEnergy = gpuEnergyJoules();
    snap.footprint = foot;
    snap->time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    return snap;
}

// Keeps a snapshot every historyStep, as far back as the longest window.
static void remember(TBSnap *snap, double window) {
    if (!snap) return;
    if (!history) history = [NSMutableArray array];
    if (history.count && (snap->time - history.lastObject->time) / 1e9 < procs_history_step(window) - 1) return;
    [history addObject:snap];
    while (history.count > 1 && (snap->time - history[1]->time) / 1e9 >= window) [history removeObjectAtIndex:0];
}

void procs_record(double window) {
    if (history.count && (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - history.lastObject->time) / 1e9 < procs_history_step(window) - 1)
        return;
    remember(takeSnap(NO), window);
}

void procs_reset(void) { history = nil; }

TBProcSample *procs_sample(double window) {
    TBSnap *cur = takeSnap(YES);
    if (!cur) return [[TBProcSample alloc] initWithGroups:@[] energyReady:NO span:0];
    // Baseline: the snapshot closest to “window ago” (at the start, the oldest there is).
    TBSnap *base = nil;
    for (TBSnap *h in history) {
        double age = (cur->time - h->time) / 1e9;
        if (age <= 0) continue;
        if (!base || fabs(age - window) < fabs((cur->time - base->time) / 1e9 - window)) base = h;
    }
    double seconds = base ? (cur->time - base->time) / 1e9 : 0;
    NSMutableDictionary<NSNumber *, TBProc *> *byApp = [NSMutableDictionary dictionary];

    for (int i = 0; i < cur->count; i++) {
        sample_t s = cur->samples[i];
        TBProc *g = groupFor(byApp, ownerOf(s.pid));
        g.memoryBytes += [cur.footprint[@(s.pid)] doubleValue];
        if (seconds > 0) {
            sample_t *old = bsearch(&s, base->samples, base->count, sizeof(sample_t), cmpSample);
            // A process started within the window counts from its start.
            uint64_t from = old && old->start == s.start && s.energy >= old->energy ? old->energy : 0;
            g.watts += (s.energy - from) / 1e9 / seconds;
        }
    }

    // GPU share: split the energy of the window in proportion to GPU time.
    double energy = cur.gpuEnergy;
    if (seconds > 0 && base.gpuTime && energy >= 0 && base.gpuEnergy >= 0 && energy >= base.gpuEnergy) {
        NSMutableDictionary<NSNumber *, NSNumber *> *delta = [NSMutableDictionary dictionary];
        double total = 0;
        for (NSNumber *pid in cur.gpuTime) {
            double d = cur.gpuTime[pid].doubleValue - base.gpuTime[pid].doubleValue;
            if (d <= 0) continue;
            delta[pid] = @(d);
            total += d;
        }
        double gpuWatts = (energy - base.gpuEnergy) / seconds;
        if (total > 0)
            for (NSNumber *pid in delta) {
                TBProc *g = groupFor(byApp, ownerOf(pid.intValue));
                g.watts += gpuWatts * delta[pid].doubleValue / total;
                if (!g.name && g.memoryBytes == 0 && g.pid == pid.intValue) g.name = cur.gpuNames[pid]; // root process without rusage
            }
    }
    cur.footprint = nil; // not needed in the history
    remember(cur, window);
    // Once the history reaches back the whole window, the menu says “last 1 min” – the baseline
    // closest to it is up to half a history step off, which isn't worth a jumping title.
    BOOL full = history.count && (cur->time - history.firstObject->time) / 1e9 >= window - 1;
    return [[TBProcSample alloc] initWithGroups:byApp.allValues energyReady:seconds > 0 span:full ? window : seconds];
}

static NSArray<TBProc *> *topOf(NSArray<TBProc *> *groups, TBProcSort sort, NSUInteger n) {
    NSArray *sorted = [groups sortedArrayUsingComparator:^NSComparisonResult(TBProc *a, TBProc *b) {
      double x = sort == TBProcSortEnergy ? a.watts : a.memoryBytes;
      double y = sort == TBProcSortEnergy ? b.watts : b.memoryBytes;
      return x > y ? NSOrderedAscending : x < y ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableArray *top = [NSMutableArray array];
    for (TBProc *g in sorted) {
        if (top.count == n) break;
        NSRunningApplication *app = g.name && g.icon ? nil : [NSRunningApplication runningApplicationWithProcessIdentifier:g.pid];
        if (!g.name) {
            NSString *name = app.localizedName;
            if (!name.length) {
                char buf[2 * MAXCOMLEN + 1] = {0};
                proc_name(g.pid, buf, sizeof buf);
                name = buf[0] ? @(buf) : [NSString stringWithFormat:@"PID %d", g.pid];
            }
            g.name = name;
        }
        if (!g.icon) g.icon = iconFor(g.pid, app);
        [top addObject:g];
    }
    return top;
}

void procs_quit(pid_t pid) {
    if (pid == getpid()) {
        [NSApp terminate:nil];
        return;
    }
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (app) [app terminate];
    else kill(pid, SIGTERM);
}
