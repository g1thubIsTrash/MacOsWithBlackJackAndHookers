# MacOsWithBlackjackAndHookers

Schlanke macOS-Hintergrund-App, die mehrere kleine Werkzeuge in einem Prozess bündelt:
Systemwerte in der Menüleiste, ein eigenes Dock und (als Prototyp) Anrufe vom Android-Handy.
Geschrieben in Go mit cgo und Objective-C/Cocoa, ohne weitere Abhängigkeiten.

Oberste Ziele sind geringer Energieverbrauch im Leerlauf und wenig Arbeitsspeicher (unter 100 MB).
Solange kein Menü offen ist und das Dock nicht benutzt wird, misst und zeichnet die App nur das Nötigste.

## Komponenten

| Ordner     | Inhalt |
|------------|--------|
| `topbar/`  | CPU/GPU, RAM und Energie in der Menüleiste, Detailmenüs mit Prozessen, Akku-Status, Lüfter auf Volllast, Menüleisten-Symbole ausblenden, Einstellungen |
| `dock/`    | Eigenes Dock bzw. Taskleiste auf jedem Bildschirm: angeheftete und laufende Apps, Dateimanager fest vorn, Ordner, Downloads, Fenster-Vorschau, Einblenden per Bildschirmkante oder Tastenkürzel |
| `phone/`   | Prototyp (Branch `android-telefon`): Der Mac meldet sich per Bluetooth als Freisprecheinrichtung beim Handy; Anrufe annehmen, ablehnen, stummschalten, über Mac-Lautsprecher oder Headset telefonieren |
| `fanhelper/` | Kleiner root-Helfer (LaunchDaemon), der die Lüfter auf Volllast oder Automatik stellt |
| `macapp/`  | Gemeinsamer Cocoa-Rahmen (App ohne Dock-Symbol) |

Die Komponenten sind unabhängig voneinander. Eine lässt sich abschalten, indem man ihre `Start()`-Zeile in `main.go` entfernt.

## Herunterladen

Die fertige App liegt als ZIP unter [Releases](../../releases/latest).
ZIP entpacken und `MacOsWithBlackjackAndHookers.app` nach `/Programme` ziehen.

Die App ist nicht von Apple notarisiert, deshalb blockiert macOS den ersten Start.
Einmalig freigeben: Systemeinstellungen → Datenschutz & Sicherheit → „Dennoch öffnen“, oder im Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/MacOsWithBlackjackAndHookers.app
```

## Selbst bauen

### Voraussetzungen

- macOS 14 oder neuer (entwickelt auf macOS 26, Apple Silicon)
- Go 1.25 oder neuer
- Xcode Command Line Tools (`xcode-select --install`)

### Bauen und starten

```sh
./build.sh
open MacOsWithBlackjackAndHookers.app
```

`build.sh` baut die App und signiert sie mit einem Zertifikat namens „TopBar Dev“, falls es im Schlüsselbund liegt.
Ohne dieses Zertifikat wird ad hoc signiert; dann fragt macOS nach jedem Build erneut nach den Rechten.
Ein eigenes Zertifikat legt man in der Schlüsselbundverwaltung unter
„Zertifikatsassistent → Zertifikat erstellen …“ an (Typ: Codesignatur).

Die App bitte immer über `open` starten, nicht das Programm im Bundle direkt aus dem Terminal.
Sonst prüft macOS die Rechte des Terminals statt der App.

## Rechte

Beim ersten Start fragt macOS nach:

- **Bedienungshilfen:** Fenster des Docks steuern, Menüleisten-Symbole ausblenden
- **Bildschirmaufnahme:** Fenster-Vorschau im Dock
- **Bluetooth und Mikrofon:** nur für den Handy-Prototyp
- **Administrator-Passwort:** einmalig, wenn der Lüfter-Helfer installiert wird

## Bedienung

Ein Rechtsklick auf eine der Anzeigen in der Menüleiste öffnet die Einstellungen:
welche Werte angezeigt werden, RAM in % oder GB, Position, Modus und Design des Docks,
Dateimanager, Tastenkürzel zum Ein- und Ausblenden des Docks sowie „Handy verknüpfen …“.

## Mitwirken

Das Repository ist öffentlich lesbar, nimmt aber keine Issues oder Pull Requests an.
Forken und im eigenen Fork weiterentwickeln ist ausdrücklich erwünscht – im Rahmen der Lizenz.

## Lizenz

Apache License 2.0, siehe [LICENSE](LICENSE) und [NOTICE](NOTICE).
