#pragma once
#include "metrics.h"

#define MB_BAR_COLS 4
#define MB_MENU_LINES 2 // 0 = memory, 1 = battery

void mb_init(void); // call on the main thread, after macapp.Init
// bar: 4 values (CPU, GPU, RAM, power), lines: header lines for the RAM and power menus,
// m: the measurement they come from. Call on the measurement thread: also measures the open menu.
void mb_update(const char **bar, const char **lines, const tb_metrics *m);
// Each tick on the measurement thread, also when nothing changed: keeps the energy history.
void mb_record(void);
int mb_live_mode(void); // 1 = live mode (every second, no smoothing); thread-safe
int mb_shown(void);     // visible displays as a TB_READ_* mask (metrics.h); thread-safe
int mb_menu_open(void); // 1 = a statistics menu is open (measure every second, values unsmoothed); thread-safe
int mb_ram_gb(void);    // 1 = show RAM in GB instead of percent; thread-safe
