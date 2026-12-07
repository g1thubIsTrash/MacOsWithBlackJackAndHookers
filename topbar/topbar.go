// Package topbar ist die Menüleisten-Komponente:
// CPU-, GPU-, RAM-Auslastung und Systemleistung in Watt, plus Ein-/Ausblenden
// von Menüleisten-Symbolen (Prinzip wie SaneBar/Hidden Bar).
package topbar

/*
#cgo CFLAGS: -fobjc-arc -Wno-unused-command-line-argument
#cgo LDFLAGS: -framework Cocoa -framework IOKit -framework UniformTypeIdentifiers -lIOReport
#include <stdlib.h>
#include "metrics.h"
#include "menubar.h"
*/
import "C"

import (
	"fmt"
	"math"
	"strings"
	"time"
	"unsafe"
)

const (
	refreshInterval = 2 * time.Second // normal
	liveInterval    = 1 * time.Second // Live-Modus
	maxStale        = time.Minute     // spätestens so lange steht ein geglätteter Wert unverändert
)

// Start legt die Menüleisten-Elemente an und startet die Messschleife.
// Muss auf dem Main-Thread nach macapp.Init aufgerufen werden.
func Start() {
	C.mb_init()
	go refreshLoop()
}

func refreshLoop() {
	C.tb_prepare_temps() // Sensorsuche einmalig hier, damit das CPU/GPU-Menü sofort öffnet
	var m C.tb_metrics
	C.tb_read(&m, C.mb_shown()) // erste Messung als Basis für die CPU-Differenz
	for {
		live := C.mb_live_mode() != 0 // Einstellung im Rechtsklick-Menü
		if live {
			time.Sleep(liveInterval)
		} else {
			time.Sleep(refreshInterval)
		}
		what := C.mb_shown()
		if what == 0 {
			continue // alle Anzeigen ausgeblendet: nichts messen
		}
		C.tb_read(&m, what)
		publish(m, what, live)
	}
}

var lastBatteryLine = "…"

func publish(m C.tb_metrics, what C.int, live bool) {
	ramPct := -1.0
	if m.ramTotalGB > 0 && m.ramUsedGB >= 0 {
		ramPct = float64(m.ramUsedGB / m.ramTotalGB * 100)
	}

	// Hysterese: kleine Schwankungen nicht anzeigen – jedes Neuzeichnen der Menüleiste kostet mehr
	// als die Messung selbst. Im Live-Modus wird jeder Wert sofort übernommen.
	now := time.Now()
	ramStep := 2.0
	if ramPct >= 70 {
		ramStep = 1
	}
	ram := pct(shownRAM.update(ramPct, ramStep, live, now))
	if C.mb_ram_gb() != 0 && shownRAM.v >= 0 && m.ramTotalGB > 0 {
		// Geglättet wird weiter in Prozent, angezeigt die belegten GB dazu.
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
		lastBatteryLine = batteryLine(m) // sonst wurde der Akku nicht gelesen: letzte Zeile behalten
	}
	lines := [C.MB_MENU_LINES]string{
		ramLine(m),
		lastBatteryLine,
	}

	var cBar [C.MB_BAR_COLS]*C.char
	var cLines [C.MB_MENU_LINES]*C.char
	for i, s := range bar {
		cBar[i] = C.CString(s)
	}
	for i, s := range lines {
		cLines[i] = C.CString(s)
	}
	C.mb_update(&cBar[0], &cLines[0]) // kopiert die Strings synchron
	for _, p := range cBar {
		C.free(unsafe.Pointer(p))
	}
	for _, p := range cLines {
		C.free(unsafe.Pointer(p))
	}
}

// steadyValue ist ein angezeigter Wert mit Hysterese.
type steadyValue struct {
	v  float64
	at time.Time // wann v zuletzt übernommen wurde
	ok bool
}

var shownCPU, shownGPU, shownRAM, shownW steadyValue

// update übernimmt einen neuen Messwert, wenn er sich um mindestens step unterscheidet,
// spätestens aber nach maxStale – damit nie dauerhaft ein veralteter Wert dasteht.
func (s *steadyValue) update(v, step float64, live bool, now time.Time) float64 {
	if live || !s.ok || v < 0 || s.v < 0 || math.Abs(v-s.v) >= step || now.Sub(s.at) >= maxStale {
		s.v, s.at, s.ok = v, now, true
	}
	return s.v
}

func ramLine(m C.tb_metrics) string {
	if m.ramUsedGB < 0 || m.ramTotalGB <= 0 {
		return "Arbeitsspeicher: –"
	}
	free := float64(m.ramTotalGB - m.ramUsedGB)
	return fmt.Sprintf("Belegt: %s GB von %.0f GB · frei: %s GB",
		num(float64(m.ramUsedGB), 1), float64(m.ramTotalGB), num(math.Max(free, 0), 1))
}

// batteryLine zeigt nur den Zustand und den Eingangsstrom. Die Akkuleistung (Spannung × Strom)
// meldet der Akku geglättet und verzögert – sie passte oft nicht zur Leistung in der Menüleiste.
func batteryLine(m C.tb_metrics) string {
	if m.hasBattery == 0 {
		if m.adapterW >= 0 {
			return "Eingang " + watt(float64(m.adapterW))
		}
		return "Kein Akku"
	}
	s := fmt.Sprintf("Akku: %d %%", int(m.batteryPct))
	switch {
	case m.charging != 0:
		s += " · lädt"
	case m.onAC != 0:
		s += " · am Netzteil"
	default:
		s += " · entlädt"
	}
	if m.onAC != 0 && m.adapterW >= 0 {
		s += " · Eingang " + watt(float64(m.adapterW))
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

// barWatt formatiert die Leistung für die Menüleiste so, dass das Feld gleich breit bleibt:
// unter 10 W mit Nachkommastelle („8,4W“), ab 10 W ohne („22W“). Ab 100 W („123W“)
// zeichnet die Menüleiste das W klein über der Zahl.
func barWatt(v float64) string {
	if v < 0 {
		return "–"
	}
	if v < 9.95 { // 9,96 würde sonst zu „10,0W“ gerundet
		return num(v, 1) + "W"
	}
	return fmt.Sprintf("%.0fW", math.Round(v))
}

// num formatiert mit deutschem Dezimalkomma.
func num(v float64, decimals int) string {
	return strings.Replace(fmt.Sprintf("%.*f", decimals, v), ".", ",", 1)
}
