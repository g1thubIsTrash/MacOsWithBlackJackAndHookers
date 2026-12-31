# MacOsWithBlackjackAndHookers

> **Note:** Everything in this repository – code, UI and this README – was vibe-coded with Claude Opus 5.5.

A lightweight macOS menu bar app that bundles several small tools into one process:

- **System stats** in the menu bar – CPU, GPU, RAM and power, with detail menus per app
- **Calendar** – weekday and date in the menu bar, a month view with events from a CalDAV server
- **Timers and alarms** – they wake the Mac from sleep and ring on time
- **Notes** – Markdown notes in the menu bar, synced with Nextcloud or any WebDAV folder
- **Dock** – a dock or taskbar on every display, with window previews and downloads
- **Menu bar tidying** – hide the menu bar icons you don't need

<p align="center"><img src="docs/images/menubar.png" alt="Menu bar with CPU/GPU, RAM, notes, power and date" width="475"></p>
<p align="center"><img src="docs/images/menubar-collapsed.png" alt="The same menu bar collapsed: icons left of the arrow are hidden" width="475"><br>
<sub>Expanded (top) and collapsed (bottom): one click on the arrow hides the icons to its left.</sub></p>

Written in Go with cgo and Objective-C/Cocoa. Go dependencies: `go-ical` and `rrule-go` (calendar) and
`goldmark` (notes preview).

The main goals are low energy use while idle and little memory (under 100 MB).
As long as no menu is open and the dock is not in use, the app measures and draws only what is necessary.

## Components

| Folder     | Contents |
|------------|----------|
| `topbar/`  | CPU/GPU, RAM and energy in the menu bar, detail menus with processes, battery status, fans at full speed, hiding menu bar icons, settings – the core, always loaded |
| `clock/`   | Weekday and date in the menu bar with a month view and events from a CalDAV server (Nextcloud …): create, edit, delete. Timers and alarms that wake the Mac from sleep |
| `notes/`   | Notes in the menu bar (list + editor), Markdown files, optionally synced with a WebDAV folder (Nextcloud Notes) |
| `dock/`    | Custom dock or taskbar on every display: pinned and running apps, file manager always first, folders, downloads, window previews, reveal via screen edge or keyboard shortcut |
| `phone/`   | Prototype on branch `android-telefon`, on hold: calls from an Android phone via Bluetooth. Call control works, but current macOS does not let third-party apps open the call audio link – details in `phone/STATUS.md` on that branch |
| `fanhelper/` | Small root helper (LaunchDaemon): fans at full speed or automatic, wake events for timers and alarms |
| `helper/`  | Connection to the root helper, shared by `topbar` (fans) and `clock` (wake events) |
| `macapp/`  | Shared Cocoa scaffolding (app without a Dock icon), module settings |

Dock, calendar, timer/alarm and notes are modules: turn them on or off under Settings → Advanced Settings….
The change takes effect after a restart (the app offers it).

## Download

The ready-to-use app is available as a ZIP under [Releases](../../releases/latest).
Unzip it and drag `MacOsWithBlackjackAndHookers.app` into `/Applications`.

The app is not notarized by Apple, so macOS blocks the first launch.
Allow it once: System Settings → Privacy & Security → “Open Anyway”, or in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/MacOsWithBlackjackAndHookers.app
```

Later versions can be installed from within the app: Advanced Settings → Updates → Check Now (or
automatically at launch). The app needs to be in a folder you can write to, e.g. `/Applications`.
Channel “Beta” also offers pre-releases (GitHub releases marked as pre-release). Versions are always
three numbers, e.g. `v0.3.0` – a beta is marked only by the pre-release flag, so it needs its own number.

## Building it yourself

### Requirements

- macOS 14 or later (developed on macOS 26, Apple silicon)
- Go 1.25 or later
- Xcode Command Line Tools (`xcode-select --install`)

### Build and run

```sh
./build.sh
open MacOsWithBlackjackAndHookers.app
```

`build.sh` builds the app and signs it with a certificate named “TopBar Dev” if it exists in the keychain.
Without that certificate the app is signed ad hoc, and macOS asks for permissions again after every build.
You can create your own certificate in Keychain Access under
“Certificate Assistant → Create a Certificate…” (type: Code Signing).

Always launch the app with `open`, not by running the binary inside the bundle directly from Terminal.
Otherwise macOS checks Terminal's permissions instead of the app's.

## Permissions

On first launch macOS asks for:

- **Accessibility:** controlling windows from the dock, hiding menu bar icons
- **Screen Recording:** window previews in the dock
- **Administrator password:** once, when the helper is installed (fan control, or waking the Mac for timers)
- **Keychain:** the CalDAV and WebDAV app passwords are stored there

## Usage

Right-clicking any of the stats in the menu bar (or the date) opens the settings: which values are
shown, Live mode, Restart and Quit.
“Advanced Settings…” opens a window with the modules and their settings: RAM in % or GB, energy time
window, dock position, mode, theme, icon size, file manager, shortcut and icons per app, calendar account, subscriptions and colors,
language and format of the date (English, German, system), wake lead and timer presets, notes servers,
device batteries, updates, backup of all settings, and an explanation of how exact the values are.

<p>
<img src="docs/images/settings-menu.png" alt="Settings menu" width="258">
<img src="docs/images/advanced-settings.png" alt="Advanced Settings, Timer &amp; Alarm page" width="460">
</p>

**Detail menus:** click a value in the menu bar. CPU/GPU shows the temperatures and the fans, RAM the apps
that use the most memory (× quits an app), energy the battery and the apps that draw the most power.

<p>
<img src="docs/images/cpu-menu.png" alt="CPU/GPU menu with temperatures and fans" width="300">
<img src="docs/images/ram-menu.png" alt="RAM menu with the most memory-hungry apps" width="300">
<img src="docs/images/energy-menu.png" alt="Energy menu with battery and app energy" width="300">
</p>

**Energy menu:** each app's share of the energy all apps use for CPU and GPU (display, Wi-Fi, SSD and
memory belong to no app) over the last minute – adjustable under Advanced Settings → Energy over –
plus the battery charge in Wh. Apps closed within that time stay in the list, marked “(closed)”.

**Hiding icons:** everything left of the arrow `│›` is hidden when you click it (`‹`). To move an icon
into the hidden part or out of it, hold ⌘ – the hidden icons appear – and ⌘-drag it (can be turned
off in Advanced Settings).

**Device batteries:** the energy menu also lists connected devices with their battery level
(headphones, mouse, keyboard …), lowest first – all, only those below a limit, or none; optionally
with a notification when one drops below it (Advanced Settings → Device Batteries).

**Backup:** Advanced Settings → Backup exports all settings to a file and imports them again.

**About the Values:** Advanced Settings explains in plain words how exact the numbers are and how the
energy shares are calculated.

**Calendar:** macOS keeps showing the time; set System Settings → Control Center → Clock Options to
date “Never” and turn off the weekday, the app shows weekday and date instead. Click the date for the
month view and events, below them timers and alarms. Set up the account via “Set Up Calendar Account…”:
server address (e.g. `https://cloud.example.com`), user name and an app password.
Recurring events are shown, but changed only on the server.
In the month view, the marks right of each day show its events: dots for events with a time, squares for
all-day events, placed by time of day (06:00 at the top, 22:00 at the bottom, all-day in the middle).
Events over several days are drawn as a bar – round ends at a clock time, square ends at day bounds.
The icon left of the month name shows two months side by side; the menu opens again in the mode and month
it was closed with. Rings pulse around the “today” button while the current month is not shown.
Double-click a day to create an event on it.

<p><img src="docs/images/calendar.png" alt="Month view with events, timers and alarms" width="300"></p>

Under Advanced Settings → Subscriptions you can add read-only calendars from a URL (`webcal://` or `.ics`),
e.g. public holidays (one click for Germany). New events always go to the main account.

**Timers and alarms** keep counting while the Mac sleeps. With the helper installed (“Install Wake Helper…”
in the menu), the Mac wakes up shortly before the deadline (default 2000 ms, Advanced Settings → Wake ahead)
and rings on time. With the lid closed nothing rings – macOS doesn't allow sound there. While it
rings, the play/pause key (F8) stops it – on the lock screen it snoozes it (5 minutes, adjustable in Advanced Settings and per timer/alarm; stopping
needs a login there). The quick timer buttons can be changed under Advanced Settings → Timer presets.
Without the calendar – or with its timer section turned off – the timer symbol in the menu bar starts
timers and alarms (Advanced Settings → Timer & Alarm → Menu bar icon). Click a running timer in the menu bar
to add a minute (+1 min), change it (pencil) or cancel it (×).

<p>
<img src="docs/images/timer-menu.png" alt="Timer menu with a running timer" width="270">
<img src="docs/images/new-timer.png" alt="New Timer or Alarm window" width="308">
<img src="docs/images/ringing.png" alt="Ring window with Snooze and Stop" width="366">
</p>

**Notes:** click the scroll icon in the menu bar. Left: notes in folders (drag notes and folders to
move them, double-click a folder to rename it), right: the editor. The first line of a note is its title,
it saves while you type. `+` creates a note, the folder icon a folder, the trash icon deletes (click twice).
Notes are sorted alphabetically (folders first); drag them to set your own order.
The kind of a note – text, to-do list (like Google Keep), plain list or Markdown – is chosen with `+` when
it is created and stays. In text notes, `+` at the top right inserts a to-do list or a list. The `#`
button switches every note between editing and a rendered preview. In lists, Enter adds an
item, ↑/↓ move between items, Tab/⇧Tab indent, ⌥⌘↑/↓ or the ≡ handle move items, checked items move to the
bottom. Drag across several items (or ⇧-click, ⌘A twice) to copy, cut or delete them together. Stored as Markdown (`- [ ]` / `- [x]` / `- `, two spaces per level).
At the top you switch between “On this Mac” and WebDAV servers (add, edit, remove – also in Advanced
Settings). For Nextcloud the server address is enough: the notes live in the “Notes” folder and show up in
the Nextcloud Notes app. Each server keeps its own notes; changed on both sides → both versions are kept.

<p>
<img src="docs/images/notes-edit.png" alt="Notes: editing a Markdown note" width="440">
<img src="docs/images/notes-preview.png" alt="Notes: the same note in the preview" width="440">
</p>

**Dock:** with Advanced Settings → Dock → Show “Auto”, move the mouse to the screen edge (or press the shortcut)
and the dock appears; with “Always” it stays visible on every screen. It shows pinned and
running apps, the file manager first. Hover an app for previews of its windows, click one to bring it
to the front. If an app runs several times (e.g. two Firefox profiles), its icon shows the windows of all
instances; with Advanced Settings → Dock → Icons per app (up to 5) further instances get their own, tinted
icon, and the last icon collects the rest. Icon size sets how large the icons are (5 levels, 2 is the default).

<p><img src="docs/images/dock-preview.png" alt="Dock on the left with a window preview" width="262"></p>

## Thanks

Many thanks to these apps – their ideas inspired this one, and some were borrowed outright:

- **SaneBar** – hiding menu bar icons
- **MultiScreenDock** – a dock on every screen
- **[Stats](https://github.com/exelban/stats)** – system stats in the menu bar
- **[DockDoor](https://github.com/ejbills/DockDoor)** – window previews in the dock

## Versions

MAJOR.MID.MINOR: MAJOR for breaking changes, MID for new features, MINOR for fixes (from 0.1.0 on).
Changes per version: [CHANGELOG.md](CHANGELOG.md). What's planned: [ROADMAP.md](ROADMAP.md).

## Contributing

This repository is publicly readable but does not accept issues or pull requests.
Forking it and continuing development in your own fork is explicitly welcome – within the terms of the license.

## License

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE).
