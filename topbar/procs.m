// Energy and memory per app – without root, without helper processes.
//
// Energy per app = CPU share + GPU share:
//   CPU: ri_energy_nj from proc_pid_rusage (the kernel's energy estimate per process, per core type and clock)
//   GPU: measured GPU energy (IOReport “Energy Model”) split by GPU time per process
//        (AppUsage/accumulatedGPUTime of the AGXDeviceUserClient entries in the IORegistry).
// Memory = sum of ri_phys_footprint (the same number as “Memory” in Activity Monitor).
// Processes of other users (root) return no rusage values; their GPU share is still counted.
#import "procs.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <IOKit/IOKitLib.h>

#include <libproc.h>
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
}
- (instancetype)initWithGroups:(NSArray<TBProc *> *)groups energyReady:(BOOL)ready {
    if ((self = [super init])) {
        _groups = groups;
        _energyReady = ready;
    }
    return self;
}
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

static sample_t *prev;
static int prevCount;
static uint64_t prevTime;
static NSMutableDictionary<NSString *, NSImage *> *iconCache;
static NSDictionary<NSNumber *, NSNumber *> *prevGPUTime; // pid → accumulatedGPUTime (ns)
static double prevGPUEnergy = -1;                         // joules, counter value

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

void procs_reset(void) {
    free(prev);
    prev = NULL;
    prevCount = 0;
    prevTime = 0;
    prevGPUTime = nil;
    prevGPUEnergy = -1;
}

TBProcSample *procs_sample(void) {
    int cap = proc_listallpids(NULL, 0) + 64;
    if (cap <= 64) return [[TBProcSample alloc] initWithGroups:@[] energyReady:NO];
    pid_t *pids = malloc(sizeof(pid_t) * cap);
    int n = proc_listallpids(pids, sizeof(pid_t) * cap);
    if (n < 0) n = 0;
    sample_t *cur = malloc(sizeof(sample_t) * (n ? n : 1));
    int count = 0;

    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    double seconds = prevTime ? (now - prevTime) / 1e9 : 0;
    NSMutableDictionary<NSNumber *, TBProc *> *byApp = [NSMutableDictionary dictionary];

    for (int i = 0; i < n; i++) {
        struct rusage_info_v6 ri;
        if (pids[i] <= 0 || proc_pid_rusage(pids[i], RUSAGE_INFO_V6, (rusage_info_t *)&ri) != 0) continue;
        sample_t s = {pids[i], ri.ri_proc_start_abstime, ri.ri_energy_nj};
        cur[count++] = s;

        TBProc *g = groupFor(byApp, ownerOf(pids[i]));
        g.memoryBytes += ri.ri_phys_footprint;

        if (seconds > 0 && prev) {
            sample_t *old = bsearch(&s, prev, prevCount, sizeof(sample_t), cmpSample);
            if (old && old->start == s.start && s.energy >= old->energy)
                g.watts += (s.energy - old->energy) / 1e9 / seconds;
        }
    }
    free(pids);

    // GPU share: split the energy since the last measurement in proportion to GPU time.
    NSMutableDictionary<NSNumber *, NSString *> *gpuNames = [NSMutableDictionary dictionary];
    NSDictionary<NSNumber *, NSNumber *> *times = gpuTimes(gpuNames);
    double energy = gpuEnergyJoules();
    if (seconds > 0 && prevGPUTime && energy >= 0 && prevGPUEnergy >= 0 && energy >= prevGPUEnergy) {
        NSMutableDictionary<NSNumber *, NSNumber *> *delta = [NSMutableDictionary dictionary];
        double total = 0;
        for (NSNumber *pid in times) {
            double d = times[pid].doubleValue - prevGPUTime[pid].doubleValue;
            if (d <= 0 || !prevGPUTime[pid]) continue;
            delta[pid] = @(d);
            total += d;
        }
        double gpuWatts = (energy - prevGPUEnergy) / seconds;
        if (total > 0)
            for (NSNumber *pid in delta) {
                TBProc *g = groupFor(byApp, ownerOf(pid.intValue));
                g.watts += gpuWatts * delta[pid].doubleValue / total;
                if (!g.name && g.memoryBytes == 0 && g.pid == pid.intValue) g.name = gpuNames[pid]; // root process without rusage
            }
    }
    prevGPUTime = times;
    prevGPUEnergy = energy;

    qsort(cur, count, sizeof(sample_t), cmpSample);
    free(prev);
    prev = cur;
    prevCount = count;
    prevTime = now;
    return [[TBProcSample alloc] initWithGroups:byApp.allValues energyReady:seconds > 0];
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
