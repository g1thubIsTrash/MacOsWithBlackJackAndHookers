# Changelog

Versions follow MAJOR.MID.MINOR: MAJOR for big steps, MID for incompatible changes, MINOR for new features.

## Unreleased

- Timer & alarm: snooze length adjustable (Advanced Settings → Snooze, default 5 min) and per timer
  or alarm in the “New Timer or Alarm” window. The ringing notification shows Stop and Snooze as
  buttons (alert style by default) and says “'Pause' to stop (if the Mac is locked, this will snooze)”.
- Timer & alarm: while it rings, a notification with Snooze and Stop buttons – the only thing that
  shows on the lock screen (Stop there snoozes, stopping needs a login). Notifications of notes and
  alarm now go through one shared handler.
- Timer & alarm: while it rings, the play/pause key (F8) stops it; on the lock screen it snoozes it
  for 5 minutes. The alarm sound is real looped playback, so the app is the “now playing” app
  meanwhile: the key reaches only the alarm (not a paused video in the browser), and the controls
  show on the lock screen.
- Timer & alarm: no more ringing with the lid closed – macOS doesn't allow sound there. The helper
  no longer disables sleep (protocol 4, the “hold” command is gone), and display off no longer
  stops the alarm on the lock screen (it didn't work). The helper's install text says so.
- Notes: the caret no longer jumps to the start of the next line while typing: the text styling
  (bold title, grey list marks) runs after an edit instead of inside it.
- Notes: typing no longer produces conflict copies and the caret no longer jumps to the next
  line: the editor kept a reference to its live text as “last saved version”, so every save
  looked like a change from elsewhere.
- Notes: no conflicts and no jumping caret when the server briefly answers with an older version
  of a note (Nextcloud shares): the sync remembers which versions this Mac had; such an answer is
  no change elsewhere, the current text goes up again instead of being overwritten.
- Notes: “Take the server's” keeps your own version in the conflict copy, nothing is lost.
- Notes: the # button at the top right switches every note between editing and a rendered preview
  (headings, lists, to-dos, tables, code; links open in the browser). Remembered; a new note
  opens for editing. The type symbols are gone.
- Notes: in text notes, + at the top right offers “Insert To-do List” and “Insert List”.
- Notes: no more conflict copies while typing. Servers that re-tag a file after an upload
  (Nextcloud shares) made every next edit look like a conflict; now a new ETag with unchanged
  content is no change. A note has at most one conflict copy, a further conflict updates it.
- Notes: the caret stays where it is when the sync changes the open note – only the changed part
  is replaced.
- Notes: the type (text, to-do list, list, Markdown) is chosen when the note is created and stays;
  typing a “#” or a checkbox no longer switches the editor. The type button only shows the type.
- Notes: a Nextcloud share link (…/s/…, also password-protected) can be used as a notes server –
  leave the user empty, the password is the share's.
- Timer & alarm item keeps the position it was dragged to, also after it was hidden; the first time it
  appears next to the date.
- ⌘C, ⌘V, ⌘X, ⌘A, ⌘Z, ⌘W work in all text fields and windows of the app.
- Battery Wh in the energy menu no longer jumps with the load: voltage without load (internal
  resistance from the battery gauge, self-calibrated from load jumps – also for aged batteries),
  energy counted down with the measured system power and drawn slowly towards the gauge.
- Notes: renaming a note only in upper/lower case no longer leaves the old name on the server
  (duplicates from this are removed on the next sync). Sync errors are logged to
  ~/Library/Logs/MacOsWithBlackjackAndHookers/notes-sync.log.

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
