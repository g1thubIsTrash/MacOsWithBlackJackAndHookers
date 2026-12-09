#pragma once

// All values < 0 mean "not available".
typedef struct {
    double cpuPct;      // total CPU usage (0-100)
    double gpuPct;      // GPU "Device Utilization %"
    double ramUsedGB;   // app memory + wired + compressed (like Activity Monitor)
    double ramTotalGB;
    double systemW;     // total system power (SMC PSTR)
    double adapterW;    // power drawn from the power adapter
    int    batteryPct;
    double batteryWh, batteryFullWh; // energy stored now / when full (< 0 = unknown)
    int    hasBattery;
    int    onAC;
    int    charging;
} tb_metrics;

// What to measure (bitmask): hidden displays cost nothing.
enum { TB_READ_CPUGPU = 1, TB_READ_RAM = 2, TB_READ_POWER = 4, TB_READ_BATTERY = 8 };
void tb_read(tb_metrics *m, int what); // values not measured are -1

// Temperatures in °C (< 0 = no sensor), fans in RPM.
typedef struct {
    double cpuAvg, cpuMax;
    double gpuAvg, gpuMax;
    double ssd;
    double battery;
    double fanRPM[4];
    int    fanCount;
} tb_temps;

void tb_prepare_temps(void); // finds the sensors once (takes a while, call in the background)
void tb_read_temps(tb_temps *t);
