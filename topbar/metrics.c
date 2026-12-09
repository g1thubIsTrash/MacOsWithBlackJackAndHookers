// Reads system values directly via Mach and IOKit APIs.
// No spawning of processes (pmset/ioreg), which keeps it very lightweight.
#include "metrics.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>

// ---------- CPU ----------

static unsigned long long prevBusy, prevTotal;

static mach_port_t host(void) { // one send right, not one per call
    static mach_port_t h;
    if (!h) h = mach_host_self();
    return h;
}

static double readCPU(void) {
    host_cpu_load_info_data_t info;
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(host(), HOST_CPU_LOAD_INFO, (host_info_t)&info, &count) != KERN_SUCCESS)
        return -1;
    unsigned long long busy = (unsigned long long)info.cpu_ticks[CPU_STATE_USER] +
                              info.cpu_ticks[CPU_STATE_SYSTEM] + info.cpu_ticks[CPU_STATE_NICE];
    unsigned long long total = busy + info.cpu_ticks[CPU_STATE_IDLE];
    double pct = -1;
    if (prevTotal && total > prevTotal)
        pct = 100.0 * (double)(busy - prevBusy) / (double)(total - prevTotal);
    prevBusy = busy;
    prevTotal = total;
    return pct;
}

// ---------- RAM ----------

static void readRAM(double *usedGB, double *totalGB) {
    *usedGB = -1;
    static double total = -1; // constant
    if (total < 0) {
        uint64_t mem = 0;
        size_t len = sizeof mem;
        if (sysctlbyname("hw.memsize", &mem, &len, NULL, 0) == 0) total = (double)mem / (1024.0 * 1024 * 1024);
    }
    *totalGB = total;

    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host(), HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS)
        return;
    uint64_t pages = (uint64_t)vm.internal_page_count - vm.purgeable_count +
                     vm.wire_count + vm.compressor_page_count;
    *usedGB = (double)(pages * vm_kernel_page_size) / (1024.0 * 1024 * 1024);
}

// ---------- GPU ----------

static long long numberFromDict(CFDictionaryRef d, CFStringRef key, int *ok) {
    long long v = 0;
    *ok = 0;
    if (!d) return 0;
    CFTypeRef n = CFDictionaryGetValue(d, key);
    if (n && CFGetTypeID(n) == CFNumberGetTypeID() && CFNumberGetValue(n, kCFNumberSInt64Type, &v))
        *ok = 1;
    return v;
}

// The GPU (IOAccelerator) is looked up once; Apple silicon has exactly one.
static double readGPU(void) {
    static io_service_t gpu;
    if (!gpu) gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"));
    if (!gpu) return -1;
    double pct = -1;
    CFTypeRef stats = IORegistryEntryCreateCFProperty(gpu, CFSTR("PerformanceStatistics"), NULL, 0);
    if (stats) {
        int ok;
        long long v = CFGetTypeID(stats) == CFDictionaryGetTypeID() ? numberFromDict(stats, CFSTR("Device Utilization %"), &ok) : 0;
        if (CFGetTypeID(stats) == CFDictionaryGetTypeID() && ok) pct = (double)v;
        CFRelease(stats);
    }
    return pct;
}

// ---------- SMC (total power, temperatures) ----------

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

static io_connect_t smcConn;
static int smcState; // 0 = not opened, 1 = open, -1 = not available
// The Go measurement loop (power) and the main thread (temperatures in the menu) share the connection.
static pthread_mutex_t smcLock = PTHREAD_MUTEX_INITIALIZER;

#define FOURCC(a, b, c, d) (((unsigned)(a) << 24) | ((unsigned)(b) << 16) | ((unsigned)(c) << 8) | (unsigned)(d))
static const unsigned kTypeFlt = FOURCC('f', 'l', 't', ' ');

static int smcCall(smc_data_t *in, smc_data_t *out) {
    size_t sz = sizeof *out;
    return IOConnectCallStructMethod(smcConn, 2, in, sizeof *in, out, &sz) == KERN_SUCCESS && out->result == 0;
}

// Call only while holding smcLock.
static int smcOpen(void) {
    if (smcState == 0) {
        smcState = -1;
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (svc && IOServiceOpen(svc, mach_task_self(), 0, &smcConn) == KERN_SUCCESS) smcState = 1;
        if (svc) IOObjectRelease(svc);
    }
    return smcState == 1;
}

static int smcKeyInfo(unsigned key, smc_keyinfo_t *info) {
    smc_data_t in = {0}, out = {0};
    in.key = key;
    in.data8 = 9; // READ_KEYINFO
    if (!smcCall(&in, &out)) return 0;
    *info = out.keyInfo;
    return 1;
}

// Reads a flt value; NAN on error.
static float smcReadFloat(unsigned key, unsigned size) {
    smc_data_t in = {0}, out = {0};
    in.key = key;
    in.keyInfo.dataSize = size;
    in.data8 = 5; // READ_BYTES
    if (!smcCall(&in, &out)) return NAN;
    float f;
    memcpy(&f, out.bytes, sizeof f);
    return f;
}

static double readSystemPower(void) {
    static int pstr; // 0 = unchecked, 1 = present, -1 = missing
    static unsigned pstrSize;
    double w = -1;
    pthread_mutex_lock(&smcLock);
    if (smcOpen()) {
        unsigned key = FOURCC('P', 'S', 'T', 'R');
        if (pstr == 0) {
            smc_keyinfo_t info;
            pstr = smcKeyInfo(key, &info) && info.dataType == kTypeFlt ? 1 : -1;
            pstrSize = info.dataSize;
        }
        if (pstr == 1) {
            float f = smcReadFloat(key, pstrSize);
            if (f >= 0) w = f;
        }
    }
    pthread_mutex_unlock(&smcLock);
    return w;
}

// ---------- Temperatures ----------

enum { kGroupCPU, kGroupGPU, kGroupSSD, kGroupBattery, kGroupFan, kGroups };
typedef struct { unsigned key, size; unsigned char group; } temp_key_t;
static temp_key_t *tempKeys;
static int tempKeyCount, tempKeysState; // 0 = not searched yet, 1 = done

static int groupFor(unsigned key) {
    char c0 = key >> 24, c1 = key >> 16, c2 = key >> 8, c3 = key;
    if (c0 == 'F' && c2 == 'A' && c3 == 'c' && c1 >= '0' && c1 <= '9') return kGroupFan; // fan speed
    if (c0 != 'T') return -1;
    if (c1 == 'p' || c1 == 'e') return kGroupCPU; // performance and efficiency cores
    if (c1 == 'g') return kGroupGPU;
    if (c1 == 'H' && c2 == '0') return kGroupSSD;
    if (c1 == 'B' && c3 == 'T') return kGroupBattery;
    return -1;
}

// Walk all SMC keys once (a few thousand calls, hence in the background at startup).
static void findTempKeys(void) {
    if (tempKeysState) return;
    tempKeysState = 1;
    smc_keyinfo_t info;
    if (!smcKeyInfo(FOURCC('#', 'K', 'E', 'Y'), &info)) return;
    smc_data_t in = {0}, out = {0};
    in.key = FOURCC('#', 'K', 'E', 'Y');
    in.keyInfo.dataSize = info.dataSize;
    in.data8 = 5;
    if (!smcCall(&in, &out)) return;
    unsigned total = FOURCC(out.bytes[0], out.bytes[1], out.bytes[2], out.bytes[3]);
    if (total > 20000) return;
    tempKeys = calloc(total, sizeof *tempKeys);
    for (unsigned i = 0; i < total; i++) {
        smc_data_t q = {0}, r = {0};
        q.data8 = 8; // READ_INDEX
        q.data32 = i;
        if (!smcCall(&q, &r)) continue;
        int g = groupFor(r.key);
        if (g < 0 || !smcKeyInfo(r.key, &info) || info.dataType != kTypeFlt) continue;
        float v = smcReadFloat(r.key, info.dataSize);
        if (g != kGroupFan && !(v > 0)) continue; // sensors reading 0 °C are not fitted
        tempKeys[tempKeyCount++] = (temp_key_t){r.key, info.dataSize, (unsigned char)g};
    }
}

void tb_read_temps(tb_temps *t) {
    double sum[kGroups] = {0}, max[kGroups] = {0};
    int count[kGroups] = {0};
    t->fanCount = 0;
    pthread_mutex_lock(&smcLock);
    if (smcOpen()) {
        findTempKeys();
        for (int i = 0; i < tempKeyCount; i++) {
            temp_key_t *k = &tempKeys[i];
            float v = smcReadFloat(k->key, k->size);
            if (k->group == kGroupFan) {
                if (v >= 0 && t->fanCount < 4) t->fanRPM[t->fanCount++] = v;
                continue;
            }
            if (!(v > 0 && v < 150)) continue;
            sum[k->group] += v;
            count[k->group]++;
            if (v > max[k->group]) max[k->group] = v;
        }
    }
    pthread_mutex_unlock(&smcLock);
    t->cpuAvg = count[kGroupCPU] ? sum[kGroupCPU] / count[kGroupCPU] : -1;
    t->cpuMax = count[kGroupCPU] ? max[kGroupCPU] : -1;
    t->gpuAvg = count[kGroupGPU] ? sum[kGroupGPU] / count[kGroupGPU] : -1;
    t->gpuMax = count[kGroupGPU] ? max[kGroupGPU] : -1;
    t->ssd = count[kGroupSSD] ? max[kGroupSSD] : -1;
    t->battery = count[kGroupBattery] ? sum[kGroupBattery] / count[kGroupBattery] : -1;
}

void tb_prepare_temps(void) {
    pthread_mutex_lock(&smcLock);
    if (smcOpen()) findTempKeys();
    pthread_mutex_unlock(&smcLock);
}

// ---------- Battery ----------

static io_service_t battery;

// ---- Battery energy ----
// Energy in the battery, without the jitter of the raw numbers. The drop when unplugging stays.
// - The gauge's figure (charge × voltage) jumps with the load: the voltage sags under load (the
//   more, the older the battery), and the remaining capacity is lowered under load by what can't
//   be drawn at that load (and raised again later). Its voltage is therefore taken without load,
//   V₀ = V − I·R, with R (internal resistance) from what the gauge has learned (WeightedRa per
//   cell), calibrated from load jumps (ΔV/ΔI) – also for batteries that don't report it, kept
//   across launches.
// - On battery the energy is counted down with the measured system power (the gauge's current
//   lags up to a minute) and drawn towards the gauge's figure over ~10 minutes, so errors don't
//   add up and an aged battery is followed. On AC it follows the gauge (lightly smoothed).
// It is only shown anew when it moved by at least 0.6 Wh.

static CFStringRef const kOhmKey = CFSTR("battery.internalResistance"); // Ω, user defaults of the app

static double gaugeResistance(void) { // Ω, 0 = not reported
    CFTypeRef d = IORegistryEntryCreateCFProperty(battery, CFSTR("BatteryData"), NULL, 0);
    double ohm = 0;
    if (d && CFGetTypeID(d) == CFDictionaryGetTypeID()) {
        CFTypeRef ra = CFDictionaryGetValue(d, CFSTR("WeightedRa"));
        if (ra && CFGetTypeID(ra) == CFArrayGetTypeID())
            for (CFIndex i = 0; i < CFArrayGetCount(ra); i++) { // cells in series: add up (mΩ)
                CFTypeRef n = CFArrayGetValueAtIndex(ra, i);
                long long mo = 0;
                if (CFGetTypeID(n) == CFNumberGetTypeID() && CFNumberGetValue(n, kCFNumberSInt64Type, &mo) && mo > 0) ohm += mo / 1000.0;
            }
    }
    if (d) CFRelease(d);
    return ohm;
}

// mAh, mV, mA: the gauge's figures; watts: system power (< 0 unknown); onAC: power adapter.
static double batteryEnergy(int mAh, int mV, int mA, double watts, int onAC) {
    static double ohm = -1, energy = -1, shown = -1, lastT;
    static int lastMV, lastMA, lastMAh, lastAC;
    double now = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    if (ohm < 0) {
        CFNumberRef saved = CFPreferencesCopyAppValue(kOhmKey, kCFPreferencesCurrentApplication);
        if (saved && CFGetTypeID(saved) == CFNumberGetTypeID()) CFNumberGetValue(saved, kCFNumberDoubleType, &ohm);
        if (saved) CFRelease(saved);
        if (!(ohm > 0)) ohm = gaugeResistance();
        if (!(ohm > 0)) ohm = 0.15; // typical 3-cell pack until calibrated
    }
    // Calibration: the gauge's voltage and current changed together (a load jump); 150 mAh ≈ 2 % charge
    // changes the voltage without load by only a few mV.
    if (lastT > 0 && now - lastT < 5 && mV != lastMV && abs(mA - lastMA) >= 400 && abs(mAh - lastMAh) <= 150) {
        double r = (double)(mV - lastMV) / (mA - lastMA); // V = V₀ + I·R
        if (r > 0.02 && r < 1.0) {
            ohm += (r - ohm) * 0.1;
            CFNumberRef n = CFNumberCreate(NULL, kCFNumberDoubleType, &ohm);
            CFPreferencesSetAppValue(kOhmKey, n, kCFPreferencesCurrentApplication);
            CFRelease(n);
        }
    }
    double dt = lastT > 0 ? now - lastT : 1e9;
    int plugged = onAC != lastAC;
    lastT = now, lastMV = mV, lastMA = mA, lastMAh = mAh, lastAC = onAC;

    double gauge = mAh * (mV - mA * ohm) / 1e6;
    if (energy < 0 || dt > 120 || plugged) energy = gauge; // start, after a pause, (un)plugged
    else if (onAC) energy += (gauge - energy) * fmin(1, dt / 30);
    else {
        if (watts > 0) energy -= watts * dt / 3600;
        energy += (gauge - energy) * fmin(1, dt / 600);
    }
    if (shown < 0 || dt > 120 || plugged || fabs(energy - shown) >= 0.6) shown = energy;
    return shown;
}

static void readBattery(tb_metrics *m) {
    m->hasBattery = 0;
    m->batteryPct = -1;
    m->batteryWh = -1;
    m->adapterW = -1;
    m->onAC = m->charging = 0;
    if (!battery)
        battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (!battery) return;
    m->hasBattery = 1;

    CFTypeRef v;
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("CurrentCapacity"), NULL, 0))) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &m->batteryPct);
        CFRelease(v);
    }
    int raw = -1, mv = -1;
    long long ma = 0; // signed: < 0 discharging (stored as an unsigned 64-bit value)
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("AppleRawCurrentCapacity"), NULL, 0))) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &raw);
        CFRelease(v);
    }
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("Voltage"), NULL, 0))) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberIntType, &mv);
        CFRelease(v);
    }
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("InstantAmperage"), NULL, 0)) ||
        (v = IORegistryEntryCreateCFProperty(battery, CFSTR("Amperage"), NULL, 0))) {
        if (CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberSInt64Type, &ma);
        CFRelease(v);
    }
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("ExternalConnected"), NULL, 0))) {
        m->onAC = CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue(v);
        CFRelease(v);
    }
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("IsCharging"), NULL, 0))) {
        m->charging = CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue(v);
        CFRelease(v);
    }
    if ((v = IORegistryEntryCreateCFProperty(battery, CFSTR("PowerTelemetryData"), NULL, 0))) {
        if (CFGetTypeID(v) == CFDictionaryGetTypeID()) {
            int ok;
            long long mw = numberFromDict(v, CFSTR("SystemPowerIn"), &ok);
            if (ok) m->adapterW = mw / 1000.0;
            // Fallback if the SMC sensor is missing: SystemLoad = system consumption
            mw = numberFromDict(v, CFSTR("SystemLoad"), &ok);
            if (ok && m->systemW < 0) m->systemW = mw / 1000.0;
        }
        CFRelease(v);
    }
    if (raw >= 0 && mv > 0) m->batteryWh = batteryEnergy(raw, mv, (int)(int32_t)ma, m->systemW, m->onAC);
}

void tb_read(tb_metrics *m, int what) {
    m->cpuPct = m->gpuPct = m->ramUsedGB = m->ramTotalGB = m->systemW = m->adapterW = -1;
    m->hasBattery = 0;
    if (what & TB_READ_CPUGPU) {
        m->cpuPct = readCPU();
        m->gpuPct = readGPU();
    }
    if (what & TB_READ_RAM) readRAM(&m->ramUsedGB, &m->ramTotalGB);
    if (what & TB_READ_POWER) {
        m->systemW = readSystemPower();
        // Battery only while the power menu is open – or as a substitute if the SMC sensor is missing.
        if ((what & TB_READ_BATTERY) || m->systemW < 0) readBattery(m);
    }
}
