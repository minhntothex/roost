<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/wordmark-dark.png">
    <img src="assets/wordmark-light.png" alt="Roost" height="72">
  </picture>
</p>

<p align="center"><b>Windows come home to roost.</b></p>

Roost is a small macOS menu bar app that remembers where your windows go for each display setup: laptop only, one monitor at home, two at the office. When you plug or unplug a display, it puts every window back where it was, so you never drag them around again.

## Features

- **Per-setup layouts.** Roost identifies the connected displays and keeps one layout for each combination.
- **Auto-save.** The layout is saved on its own once your windows stop moving. Saving pauses while displays are changing, so the mess macOS makes during a plug/unplug is never recorded.
- **Auto-arrange.** About 2 seconds after a display is plugged in or removed, windows go back to their saved positions, with a second pass 3 seconds later for slow apps.
- **Shortcuts.** <kbd>⌃</kbd><kbd>⌥</kbd><kbd>S</kbd> saves the layout now, <kbd>⌃</kbd><kbd>⌥</kbd><kbd>R</kbd> arranges windows now.
- **Launch at Login** from the menu.
- Windows on other Spaces stay in the saved layout instead of being dropped.

## Requirements

- macOS 13 Ventura or later
- Xcode Command Line Tools (`xcode-select --install`). The full Xcode app is not needed.

## Install

```sh
git clone https://github.com/minhntothex/roost.git
cd roost
./build.sh install          # builds, runs the self-test, copies Roost.app to /Applications
open /Applications/Roost.app
```

Then give Roost the Accessibility permission it needs to move windows:

1. macOS shows a prompt on first launch. If you miss it, open **System Settings → Privacy & Security → Accessibility**.
2. Turn on **Roost**.
3. Optional: open the Roost menu and turn on **Launch at Login**.

## Usage

Roost lives in the menu bar as a small **r** icon.

| Menu item | Shortcut | What it does |
|---|---|---|
| Displays: … | | The displays Roost sees right now |
| Layout: N windows · saved at … | | The layout stored for this display setup |
| Save Layout Now | <kbd>⌃</kbd><kbd>⌥</kbd><kbd>S</kbd> | Saves the current window positions immediately |
| Arrange Windows Now | <kbd>⌃</kbd><kbd>⌥</kbd><kbd>R</kbd> | Moves windows back to the saved layout |
| Auto-Arrange on Display Change | | Arrange automatically when displays change (on by default) |
| Launch at Login | | Start Roost when you log in |

A typical first run:

1. Arrange your windows the way you like at your desk.
2. Press <kbd>⌃</kbd><kbd>⌥</kbd><kbd>S</kbd>, or just wait: auto-save picks it up within about 20 seconds.
3. Do the same at home and with the laptop alone. Each setup gets its own layout.
4. From then on, plugging or unplugging a display restores the matching layout.

Apps you open after a display change are not arranged automatically. Press <kbd>⌃</kbd><kbd>⌥</kbd><kbd>R</kbd> when you want them in place.

## How it works

- Each display has a stable UUID. The sorted set of connected UUIDs identifies the setup.
- Window positions come from the macOS Accessibility API and are stored relative to the display they sit on, so a different display arrangement does not break them.
- Windows are matched by window ID first, then by title, then by order. Window IDs survive plugging and unplugging, and titles help after an app restarts.
- Layouts are stored in `~/Library/Application Support/Roost/layouts.json`.

## Limitations

- Only windows on the current Space can be moved. Full-screen windows are skipped.
- After an app restarts, its windows get new IDs. Roost then falls back to titles and order, which can swap two similar windows.
- If an app refuses to move during an arrange, auto-save may record that wrong position about 15 seconds later.
- Roost is ad-hoc signed with an identifier-only requirement, so the Accessibility grant survives rebuilds. That is fine for personal use. Sign it with a Developer ID before you hand it to anyone else.

## Development

```sh
./build.sh           # build into ./build and run the self-test
./build.sh install   # also copy to /Applications
```

| File | Purpose |
|---|---|
| `main.swift` | The whole app: display detection, save/restore, menu, shortcuts, logo drawing, self-test |
| `build.sh` | Compiles with `swiftc`, generates the app icon, signs the bundle |
| `Info.plist` | Bundle metadata (menu bar only, no Dock icon) |
| `assets/` | README images, generated with `Roost --make-wordmark assets` |

The app icon and the menu bar icon are drawn in code from the same shape, so there are no image files to keep in sync.
