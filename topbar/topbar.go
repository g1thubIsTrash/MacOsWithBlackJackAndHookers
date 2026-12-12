// Package topbar is the menu bar component:
// CPU, GPU and RAM usage and system power in watts, plus showing/hiding
// menu bar icons (same approach as SaneBar/Hidden Bar).
package topbar

/*
#cgo CFLAGS: -fobjc-arc -Wno-unused-command-line-argument
#cgo LDFLAGS: -framework Cocoa -framework IOKit -framework UniformTypeIdentifiers -framework IOBluetooth -framework UserNotifications -lIOReport
#include <stdlib.h>
#include "metrics.h"
#include "menubar.h"
*/
import "C"

import (
	"fmt"
	"math"
	"time"
	"unsafe"

	_ "topBarExtention/helper" // links the helper client used by fan.m
)

const (
	refreshInterval = 2 * time.Second // normal
	liveInterval    = 1 * time.Second // live mode
	maxStale        = time.Minute     // longest time a smoothed value stays unchanged
)

// Start creates the menu bar items and starts the measurement loop.
// Must be called on the main thread after macapp.Init.
func Start() {
	C.mb_init()
	go refreshLoop()
}

func refreshLoop() {
	if C.mb_shown()&C.TB_READ_CPUGPU != 0 {
		C.tb_prepare_temps() // sensor discovery once here, so the CPU/GPU menu opens instantly
	}
	var m C.tb_metrics
	C.tb_read(&m, C.mb_shown()) // first measurement as the baseline for the CPU delta
	for {
		// While a menu is open: every second and unsmoothed, so the menu bar and the menu show
		// the same numbers (they come from the same measurement, see mb_update).
		interval := refreshInterval
		if C.mb_live_mode() != 0 || C.mb_menu_open() != 0 {
			interval = liveInterval
		}
		wait := time.NewTimer(interval)
		select {
		case <-wait.C:
		case <-kick: // a menu was opened: measure right away
			wait.Stop()
		}
		what := C.mb_shown()
		if what == 0 {
			<-resume                    // all displays hidden: sleep until one is shown again
			C.tb_read(&m, C.mb_shown()) // fresh baseline for the CPU delta
			continue
		}
		C.tb_read(&m, what)
		C.mb_record() // energy history every 10 s (no-op in between)
		open := C.mb_menu_open() != 0
		publish(m, what, C.mb_live_mode() != 0 || open, open)
	}
}

// kick triggers a measurement immediately (topbarKick: a menu was opened).
var kick = make(chan struct{}, 1)

//export topbarKick
func topbarKick() {
	select {
	case kick <- struct{}{}:
	default:
	}
}

// resume wakes the measurement loop after displays were shown again (topbarResume).
var resume = make(chan struct{}, 1)

//export topbarResume
func topbarResume() {
	select {
	case resume <- struct{}{}:
	default: // already signalled
	}
}

var (
	lastBatteryLine = "…"
	lastBar         [C.MB_BAR_COLS]string
	lastLines       [C.MB_MENU_LINES]string
)

func publish(m C.tb_metrics, what C.int, live, menuOpen bool) {
	ramPct := -1.0
	if m.ramTotalGB > 0 && m.ramUsedGB >= 0 {
		ramPct = float64(m.ramUsedGB / m.ramTotalGB * 100)
	}

	// Hysteresis: don't show small fluctuations – every menu bar redraw costs more
	// than the measurement itself. In live mode every value is taken immediately.
	now := time.Now()
	ramStep := 2.0
	if ramPct >= 70 {
		ramStep = 1
	}
	ram := pct(shownRAM.update(ramPct, ramStep, live, now))
	if C.mb_ram_gb() != 0 && shownRAM.v >= 0 && m.ramTotalGB > 0 {
		// Smoothing still happens in percent; the used GB are shown alongside.
		ram = num(shownRAM.v/100*float64(m.ramTotalGB), 1) + "G"
	}
	wattStep := 1.0
	if m.systemW < 10 {
		wattStep = 0.5
	}
	bar := [C.MB_BAR_COLS]string{
		pct(shownCPU.update(float64(m.cpuPct), 2, live, now)),
		pct(shownGPU.update(float64(m.gpuPct), 2, live, now)),
		ram,
		barWatt(shownW.update(float64(m.systemW), wattStep, live, now)),
	}
	if what&C.TB_READ_BATTERY != 0 {
		lastBatteryLine = batteryLine(m) // otherwise the battery wasn't read: keep the last line
	}
	lines := [C.MB_MENU_LINES]string{lastLines[0], lastBatteryLine}
	if menuOpen || lastLines[0] == "" {
		lines[0] = ramLine(m) // changes every tick – only needed while a menu shows it
	}
	// Nothing changed (the usual case thanks to the hysteresis): don't wake the main thread.
	// With a menu open every tick goes through: the menu's per-app values are measured in mb_update.
	if !menuOpen && bar == lastBar && lines == lastLines {
		return
	}
	lastBar, lastLines = bar, lines

	var cBar [C.MB_BAR_COLS]*C.char
	var cLines [C.MB_MENU_LINES]*C.char
	for i, s := range bar {
		cBar[i] = C.CString(s)
	}
	for i, s := range lines {
		cLines[i] = C.CString(s)
	}
	C.mb_update(&cBar[0], &cLines[0], &m) // copies everything synchronously
	for _, p := range cBar {
		C.free(unsafe.Pointer(p))
	}
	for _, p := range cLines {
		C.free(unsafe.Pointer(p))
	}
}

// steadyValue is a displayed value with hysteresis.
type steadyValue struct {
	v  float64
	at time.Time // when v was last taken
	ok bool
}

var shownCPU, shownGPU, shownRAM, shownW steadyValue

// update takes a new reading if it differs by at least step,
// but no later than after maxStale – so an outdated value never sticks around.
func (s *steadyValue) update(v, step float64, live bool, now time.Time) float64 {
	if live || !s.ok || v < 0 || s.v < 0 || math.Abs(v-s.v) >= step || now.Sub(s.at) >= maxStale {
		s.v, s.at, s.ok = v, now, true
	}
	return s.v
}

func ramLine(m C.tb_metrics) string {
	if m.ramUsedGB < 0 || m.ramTotalGB <= 0 {
		return "Memory: –"
	}
	free := float64(m.ramTotalGB - m.ramUsedGB)
	return fmt.Sprintf("Used: %s GB of %.0f GB · free: %s GB",
		num(float64(m.ramUsedGB), 1), float64(m.ramTotalGB), num(math.Max(free, 0), 1))
}

// batteryLine shows only the state and the input power. The battery reports its own power
// (voltage × current) smoothed and delayed – it often didn't match the power in the menu bar.
func batteryLine(m C.tb_metrics) string {
	if m.hasBattery == 0 {
		if m.adapterW >= 0 {
			return "Power adapter: " + watt(float64(m.adapterW))
		}
		return "No battery"
	}
	s := fmt.Sprintf("Battery %d%%", int(m.batteryPct))
	if m.batteryWh >= 0 {
		s += fmt.Sprintf(" (%.0f Wh)", float64(m.batteryWh))
	}
	switch {
	case m.charging != 0:
		s += " · charging"
	case m.onAC != 0:
		s += " · on AC power"
	default:
		s += " · discharging"
	}
	if m.onAC != 0 && m.adapterW >= 0 {
		// What the adapter delivers (system + charging) – not the system power in the menu bar.
		s += " · AC " + barWatt(float64(m.adapterW))
	}
	return s
}

func pct(v float64) string {
	if v < 0 {
		return "–"
	}
	return fmt.Sprintf("%.0f%%", v)
}

func watt(v float64) string {
	if v < 0 {
		return "–"
	}
	if v >= 100 {
		return fmt.Sprintf("%.0fW", v)
	}
	return num(v, 1) + "W"
}

// barWatt formats the power for the menu bar so the field keeps the same width:
// below 10 W with one decimal (“8.4W”), from 10 W without (“22W”). From 100 W (“123W”)
// the menu bar draws the W small above the number.
func barWatt(v float64) string {
	if v < 0 {
		return "–"
	}
	if v < 9.95 { // 9.96 would otherwise round to “10.0W”
		return num(v, 1) + "W"
	}
	return fmt.Sprintf("%.0fW", math.Round(v))
}

// num formats with a decimal point.
func num(v float64, decimals int) string {
	return fmt.Sprintf("%.*f", decimals, v)
}
