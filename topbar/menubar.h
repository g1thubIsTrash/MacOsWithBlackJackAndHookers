#pragma once

#define MB_BAR_COLS 4
#define MB_MENU_LINES 2 // 0 = Arbeitsspeicher, 1 = Akku

void mb_init(void); // auf dem Main-Thread aufrufen, nach macapp.Init
// bar: 4 Werte (CPU, GPU, RAM, Leistung), lines: Kopfzeilen für das RAM- und das Leistungsmenü
void mb_update(const char **bar, const char **lines);
int mb_live_mode(void); // 1 = Live-Modus (jede Sekunde, ohne Glättung); threadsicher
int mb_shown(void);     // sichtbare Anzeigen als Maske TB_READ_* (metrics.h); threadsicher
int mb_ram_gb(void);    // 1 = RAM in GB statt Prozent anzeigen; threadsicher
