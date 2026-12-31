# Changelog

Versions follow MAJOR.MID.MINOR (from 0.1.0 on): MAJOR for breaking changes, MID for new features,
MINOR for fixes. Up to 0.0.2 the parts were counted differently (MID for incompatible changes, MINOR
for new features).

## Unreleased

- Dock: **Icon size** in five levels (Advanced Settings → Dock), for the dock and the Linux taskbar. Level 2 is
  the size so far and the default, level 1 is smaller, 3 to 5 are larger. The Linux taskbar now also gets
  smaller icons if they would not fit on the screen, as the dock already did.
- Dock: apps that start in the background and get their window later (games in CrossOver/Wine) now appear by
  themselves; before, only when some other app was launched or quit. Menu bar apps also stay in the dock
  while their window is minimized or on another Space.
- Window previews: also windows on another Space or in full screen, and windows above the normal level (full
  screen games, “always on top”). Clicking such a preview switches to its Space.
- Energy and RAM menu: an app started by another one (a game in CrossOver) has its own entry instead of being
  counted for the app that started it. What runs only for it – Wine's own processes, Metal's shader
  compiler – counts for the game too.
- Notes: several items of a list or to-do list can be selected – drag across them, ⇧-click, ⇧↑/⇧↓ or ⌘A twice –
  and copied, cut or deleted together (⌘Z brings them back). Several lines pasted into a list become items.
- Timers: running timers can be changed. In the timer menu, **+1 min** makes one longer, the pencil opens it to
  change the time left, name and snooze (for alarms the time).

## 0.3.0

- Energy menu: an app that was closed stays in the list, marked “(closed)”, as long as its use lies within
  the time shown (Energy over). Before, it disappeared right away and the shares of all other apps jumped
  up. The same goes for ended helpers of an app that keeps running, and for the graphics energy, which was
  given to the other apps. Closed and opened again counts as one entry.
- Dock: apps running several times (e.g. a second Firefox with its own profile, `open -n`) show the windows
  of all their instances. New in Advanced Settings → Dock: **Icons per app** (1–5, default 1) gives each
  further instance its own icon next to the first, the last icon collects all remaining instances; **Color
  filter** is the color these further icons are tinted with, each one stronger. Clicking, closing and
  quitting go to the instance concerned; closing the last window of an instance quits only that one.
  “Quit All (n)” on an icon with several instances quits all of them.

## 0.2.1

- Device batteries: Nag mode (Advanced Settings → Device Batteries) repeats the low-battery
  notification every 5 minutes as long as a device stays below the limit, instead of only the first
  time. (A small feature in a MINOR version, to test the in-app update from 0.2.0.)

## 0.2.0

**Menu bar**
- Hiding icons: bar and arrow look like one item “│›” (an invisible separator placed right next to the
  arrow at every launch) – nothing can end up between them. Holding ⌘ shows the hidden icons, so icons
  can be ⌘-dragged into the hidden part also while it is collapsed (can be turned off: Advanced
  Settings → Menu Bar). CPU/GPU starts in the hidden part on a new install.
- Energy menu: each app's share over the last x minutes (Advanced Settings → Menu Bar → Energy over,
  0.5 – 60 min, typed or in half-minute steps, default 1 min). The app keeps the energy counters every
  10 s (long windows: 60 readings in all), so the menu shows the whole time right away instead of
  jumpy values from the last seconds. Right after launch the title counts up the time measured so far
  (“last 40 s”, “last 1:10”), from then on it stays at “last 1 min”.
- Device batteries in the energy menu, above the apps: connected devices that report their battery
  (Bluetooth headphones with both earbuds and case, mouse, keyboard, trackpad …), lowest first.
  Advanced Settings → Device Batteries: Off / All / Below X % (default 20 %), and a notification when
  a device drops below X % – also with the list turned off (checked every 5 minutes).
- Settings menu: Restart above Quit; orange with the reason when a restart is needed (modules turned
  on or off, a new version installed). Advanced Settings → Modules shows it too, with “Restart Now”.
- Advanced Settings → About the Values: how exact the values are and how the energy shares are
  calculated, in plain words; it follows the current settings.

**Dock**
- Advanced Settings → Dock → Show “Always” keeps the dock visible on every screen all the time; “Auto”
  is the behaviour so far (screen edge or shortcut, hides after a selection).
- The clock of the Linux taskbar can show time and date, only the time, or nothing (Advanced Settings
  → Dock → Clock).
- The dock settings (Position, Mode, Show, Theme) moved from the settings menu to Advanced Settings → Dock.

**Timer & alarm**
- Optional timer symbol in the menu bar (Advanced Settings → Timer & Alarm → Menu bar icon) to start
  timers and alarms without the calendar menu; the timer section of the calendar menu can be turned
  off (Advanced Settings → Calendar → Timer & Alarm, which turns the symbol on).

**Updates and backup**
- Advanced Settings → Updates: Check Now looks for a newer release on GitHub; after you confirm, the
  app downloads it, checks it (same app, valid signature), replaces itself and restarts. At launch:
  Off (default), Ask or Install. A found update also shows in the settings menu. Channel Stable or
  Beta: Beta also offers pre-releases (shown as “beta”). Versions are always three numbers
  (MAJOR.MID.MINOR); a beta is only marked by GitHub's pre-release flag.
- Advanced Settings → Backup: export all settings to a file and import them again (passwords stay in
  the keychain); importing restarts the app.

**Fixes**
- The detail menus (CPU/GPU, RAM, energy) are built fresh on every open, so settings such as Top apps
  apply right away instead of after a restart.
- The collapsed menu bar stays collapsed after a restart.
- Notes, lists: long items wrap and grow while editing, like in the preview (before, the field stayed
  one line high and scrolled).
- Advanced Settings → Notes: the Add/Edit/Remove buttons are in their own row, no longer cut off.

**Other**
- ROADMAP.md with the planned features; README with screenshots of every feature.

## 0.1.0

**Timer & alarm**
- Play/pause key (F8) while it rings: stops it; on the lock screen it snoozes it (stopping needs a
  login there). The alarm sound is real looped playback, so the key reaches only the alarm (not a
  paused video in the browser). Explained in Advanced Settings.
- Snooze length adjustable: Advanced Settings → Snooze (default 5 min) and per timer or alarm in the
  “New Timer or Alarm” window.
- On the lock screen a notification with Stop and Snooze buttons (Stop there snoozes); unlocked, the
  ring window is enough.
- Fixes: snoozing while another alarm becomes due no longer loses it; the snooze length chosen for a
  new timer no longer lands on another timer; a deleted timer no longer keeps the Mac awake; the
  play/pause key goes back to other players after ringing. Notifications of notes and alarm go through one shared handler.
- No more ringing with the lid closed – macOS allows no sound there. The helper no longer disables
  sleep (protocol 4, the “hold” command is gone); the install text explains both limits.
- The timer item keeps the position it was dragged to, also after it was hidden; the first time it
  appears next to the date.

**Notes**
- Typing works like in other notes apps: the caret stays where it is (also when the sync changes the
  open note – only the changed part is replaced), and no more conflict copies while typing.
  Causes fixed: a live reference as “last saved version”, styling inside the edit, servers that
  re-tag files after an upload, and servers briefly answering with an older version (Nextcloud
  shares) – the sync remembers which versions this Mac had.
- A note has at most one conflict copy. “Take the server's” keeps your own version in it.
- The # button at the top right switches every note between editing and a rendered Markdown preview
  (headings, lists, to-dos, tables, code; links open in the browser). The type symbols are gone.
- The type (text, to-do list, list, Markdown) is chosen when the note is created and stays. In text
  notes, + at the top right offers “Insert To-do List” and “Insert List”.
- A Nextcloud share link (…/s/…, also password-protected) can be used as a notes server – leave the
  user empty, the password is the share's.
- A to-do list or list rewritten as plain text elsewhere is shown as text instead of hiding it (and
  losing it on the next edit); a note deleted on the server forgets its kind.
- The preview's web view exists only while the preview is shown (less memory).
- Renaming a note only in upper/lower case no longer leaves the old name on the server. Sync errors
  are logged to ~/Library/Logs/MacOsWithBlackjackAndHookers/notes-sync.log.

**Other**
- README: thanks to SaneBar, MultiScreenDock, Stats and DockDoor, which inspired this app.
- ⌘C, ⌘V, ⌘X, ⌘A, ⌘Z, ⌘W work in all text fields and windows of the app.
- Battery Wh in the energy menu no longer jumps with the load: voltage without load (internal
  resistance from the battery gauge, self-calibrated from load jumps – also for aged batteries),
  energy counted down with the measured system power and drawn slowly towards the gauge.

## 0.0.2

New modules – turn them on or off under Settings → Advanced Settings… (takes effect after a restart).

**Calendar**
- Weekday and date in the menu bar (language and format selectable, incl. German); macOS keeps showing the time.
- Month view with marks right of each day: dots for events with a time, squares for all-day events, bars for
  events over several days, placed by time of day. Two months side by side; opens as it was closed.
- Own CalDAV client (Nextcloud …): create, edit and delete events. Read-only subscriptions (webcal/ICS),
  e.g. public holidays in one click. Colors per calendar. Double-click a day for a new event.

**Timer & alarm**
- Quick timers (editable presets), custom timers and alarms in the date menu.
- Own menu bar item next to the date: countdown of the next timer with its name, an alarm clock while
  alarms are set; click for the list of all timers and alarms. Hidden while nothing is set.
- Timers and alarms can be named. One window for both (Timer/Alarm switch), also via a global shortcut
  (Advanced Settings → Timer & Alarm, none by default).
- Wakes the Mac from sleep shortly before the deadline (wake lead adjustable in ms) – also with the lid
  closed. On the lock screen, the power/Touch ID key or closing the lid stops the alarm.

**Notes**
- Notes in the menu bar: folder tree, text, to-do lists (like Google Keep) and plain lists with indenting.
- Stored as Markdown; optionally synced with WebDAV servers (Nextcloud Notes), switchable per server.
- Four kinds, chosen when creating a note and recognized from the content: text (with inline lists and
  to-dos), to-do list (an entry is done once it and all its children are done), list, plain Markdown.
- Indented entries move together with their parent.
- Syncs when the notes open or close (or lose focus) and via the sync button; conflicts show up as a
  notification and can be resolved in the note (keep mine / keep server / keep both).
- Assignable global shortcut (Advanced Settings).

**Menu bar and dock**
- Energy menu shows each app's share of the CPU and GPU energy, battery charge in Wh.
- Advanced Settings is a window with a page list: modules, menu bar (RAM unit, number of top apps 3–20),
  dock, calendar, date, timer, notes.
- RAM menu also shows “Other apps” and “System” (kernel, macOS services, shared memory), so the rows add up to “Used”.
- Statistics menus: the menu bar, header line and every row come from one and the same measurement (opening a menu measures immediately, then every second). The energy header shows the adapter input as “AC”.
- Dock: the screen edge reacts again when the dock got stuck after a selection, a drag or a menu.

**Performance and fixes**
- Idle: the menu bar only wakes the main thread when a shown value changes (~10× fewer wakeups);
  GPU, RAM size and host port are looked up once; calendar and notes sync every 30 min in the background
  (opening them syncs right away); recurring events are expanded once instead of on every query.
- Notes: changing only the case of a title no longer deletes the note; a sync folder missing on the server
  no longer deletes the local notes; switching servers waits for a running sync.
- Fixed crashes: today pulse in the calendar, calendar dots in the event dialog.
- Dock: a failed window capture no longer offers “Quit” for an app that has windows.

**Helper**
- The root helper (fans) now also schedules wake events and keeps the Mac awake while an alarm rings.
  Update it once via “Update Wake Helper…” in the date menu (asks for the administrator password).

## 0.0.1

First release: CPU/GPU, RAM and energy in the menu bar, hiding menu bar icons, custom dock.
