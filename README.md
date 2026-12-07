# MacOsWithBlackjackAndHookers

> **Note:** Everything in this repository – code, UI and this README – was vibe-coded with Claude Opus 5.5.

A lightweight macOS background app that bundles several small tools into one process:
system stats in the menu bar, a custom dock and (as a prototype) phone calls from an Android phone.
Written in Go with cgo and Objective-C/Cocoa, with no further dependencies.

The main goals are low energy use while idle and little memory (under 100 MB).
As long as no menu is open and the dock is not in use, the app measures and draws only what is necessary.

## Components

| Folder     | Contents |
|------------|----------|
| `topbar/`  | CPU/GPU, RAM and energy in the menu bar, detail menus with processes, battery status, fans at full speed, hiding menu bar icons, settings |
| `dock/`    | Custom dock or taskbar on every display: pinned and running apps, file manager always first, folders, downloads, window previews, reveal via screen edge or keyboard shortcut |
| `phone/`   | Prototype (branch `android-telefon`): the Mac registers with the phone as a Bluetooth hands-free device; answer, decline and mute calls, talk through the Mac's speakers or a headset |
| `fanhelper/` | Small root helper (LaunchDaemon) that switches the fans between full speed and automatic |
| `macapp/`  | Shared Cocoa scaffolding (app without a Dock icon) |

The components are independent of each other. To disable one, remove its `Start()` line in `main.go`.

## Download

The ready-to-use app is available as a ZIP under [Releases](../../releases/latest).
Unzip it and drag `MacOsWithBlackjackAndHookers.app` into `/Applications`.

The app is not notarized by Apple, so macOS blocks the first launch.
Allow it once: System Settings → Privacy & Security → “Open Anyway”, or in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/MacOsWithBlackjackAndHookers.app
```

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
- **Bluetooth and microphone:** only for the phone prototype
- **Administrator password:** once, when the fan helper is installed

## Usage

Right-clicking any of the stats in the menu bar opens the settings:
which values are shown, RAM in % or GB, dock position, mode and theme,
file manager, keyboard shortcut to show and hide the dock, and “Link Phone…”.

## Contributing

This repository is publicly readable but does not accept issues or pull requests.
Forking it and continuing development in your own fork is explicitly welcome – within the terms of the license.

## License

Apache License 2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE).
