#pragma once

// Alle Werte < 0 bedeuten "nicht verfügbar".
typedef struct {
    double cpuPct;      // CPU-Auslastung gesamt (0-100)
    double gpuPct;      // GPU "Device Utilization %"
    double ramUsedGB;   // App-Speicher + Wired + Komprimiert (wie Aktivitätsanzeige)
    double ramTotalGB;
    double systemW;     // Gesamtleistung des Systems (SMC PSTR)
    double adapterW;    // Leistung aus dem Netzteil
    int    batteryPct;
    int    hasBattery;
    int    onAC;
    int    charging;
} tb_metrics;

// Was gemessen wird (Bitmaske): Ausgeblendete Anzeigen kosten nichts.
enum { TB_READ_CPUGPU = 1, TB_READ_RAM = 2, TB_READ_POWER = 4, TB_READ_BATTERY = 8 };
void tb_read(tb_metrics *m, int what); // nicht gemessene Werte sind -1

// Temperaturen in °C (< 0 = kein Sensor), Lüfter in U/min.
typedef struct {
    double cpuAvg, cpuMax;
    double gpuAvg, gpuMax;
    double ssd;
    double battery;
    double fanRPM[4];
    int    fanCount;
} tb_temps;

void tb_prepare_temps(void); // sucht die Sensoren einmalig (dauert etwas, im Hintergrund aufrufen)
void tb_read_temps(tb_temps *t);
