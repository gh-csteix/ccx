# CCX

**Control · Command · X** is a native macOS menu bar app for screenshots, floating pins and screen recordings.
Press **⌃⌘X**, select an area, then press **⌘C** to copy it, **Return** to pin it or **T** to copy recognized text.

CCX runs offline by default. Screenshots, recordings and Apple Vision OCR stay on your Mac.
CCX requires no account, includes no telemetry and uses only native Apple frameworks.

[Download for macOS](https://github.com/gh-csteix/ccx/releases/latest) · [Shortcuts](#keyboard-shortcuts) · [Privacy](#privacy-and-storage) · [Changelog](CHANGELOG.md) · [Build from source](#building-from-source)

## Installation

1. Download the universal DMG or ZIP for macOS 15 or later on Apple silicon or Intel.
2. Open the disk image or unzip the archive. Drag **CCX.app** into **Applications** and launch it.
3. Grant **Screen & System Audio Recording** when prompted, then quit and reopen CCX.
4. Click the CCX menu bar icon. CCX has no Dock icon. To find it again, open CCX from Spotlight.
   When idle, it opens the setup guide, menu or Settings depending on permissions and icon visibility.

**Accessibility** is optional. It enables finer selection of interface elements, automatic scrolling and
background pinch handling over pins. Manual scrolling works without it. **Microphone** is needed only for narration.

In **Settings**, choose whether to launch at login. The interface follows the system language, with English
as the fallback. You can switch between English and Simplified Chinese without restarting.

## Capture, pin and record

| To do this | Start here |
| --- | --- |
| Capture a window or region | Press `⌃⌘X`. Click a highlighted target, drag a rectangle or press `⌘A` for the current display. |
| Capture a menu or tooltip | Select an area and press `D`. Right-click the timer to cycle 3, 5 and 10 seconds. Reopen the menu during the countdown. |
| Capture a long page | Select the scrolling area and press `L`. Scroll the document while watching the preview, then choose a finish action. |
| Copy text or a code | Select an area and press `T`. Recognition handles Chinese and English locally. Very tall captures can skip the initial barcode scan. |
| Keep a reference visible | Press `Return` on a snip or open the CCX menu and press `⌘V` to pin an image, text or a HEX color. Pins float across Spaces and full-screen apps. |
| Reuse a capture | Click a **Recent Snips** thumbnail to pin or reveal it. Right-click to copy, recognize text or save the original PNG. |
| Record the selection | Press `R` after selecting an area. Choose MP4 (H.264), MOV (HEVC) or silent GIF. MP4 and MOV can include system audio and a microphone. |

Press **?** in a snip or on a pin for shortcuts that apply to the current tool.

## Privacy and storage

Open **Settings → Storage & Privacy** to change **History**, **Private Clipboard** or the recordings folder.

| History | What CCX keeps |
| --- | --- |
| Keep Last 20 (default) | Up to 20 recent snips in a private local cache. |
| Clear After 24h | Up to 20 recent snips, with entries removed when they expire. CCX rechecks on launch, wake and clock changes. |
| Clear on Quit | Snip history in memory for this session. Switching to this mode clears the disk cache. |
| Don't Save | No Recent Snips. Switching to this mode clears existing snip history. |

**Clipboard.** CCX asks macOS to keep copies on this Mac. Private Clipboard is on by default and asks compatible
clipboard managers to skip them. Other local apps can ignore those markers. Opening the menu checks available
types. CCX reads external content when you ask to pin it and skips items marked private or transient.

**Saving.** Quick Save starts in `~/Pictures` for PNGs and `~/Movies/CCX` for recordings. CCX reuses eligible
local folders and skips network shares, symlinks and recognized cloud locations. **Save As** honors your choice,
including a shared or synced folder. Third-party software can also sync ordinary local folders.

**Clearing data.** The three controls have different scopes. None deletes files you saved separately.

| Control | What it clears |
| --- | --- |
| Menu → Clear recent snips | Recent screenshots and their cached previews. |
| Menu → Clear clipboard | The current system clipboard, **even when another app copied the item**, and temporary clipboard recordings. |
| Settings → Storage & Privacy → Clear Snip History | Recent snips, closed pins and temporary clipboard recordings. Clears the clipboard only if CCX still owns the current item. |

History settings apply to snips. Copying a recording needs a temporary file. Save a permanent copy before
clearing the clipboard, changing history settings or quitting. See [Security and privacy](SECURITY.md)
for locations, cleanup and limits.

### Background activity

CCX restores large snips from small previews and uses the originals for copying, pinning, OCR and export.
The 24-hour policy schedules the next expiration instead of scanning on every menu opening. Pin gesture
monitors stop when all pins are hidden, closed or in click-through mode. Permission polling stops when the
last window using it closes.

Expand **Settings → Resource Usage** for memory and cache sizes. The guide explains when CCX captures the
screen and checks for updates. It does not measure CPU load, battery drain or network traffic.

## Updates

**Settings → Updates** starts at **Offline**, including when upgrading from older update preferences.
Release notes are bundled with CCX. You can read them offline.

| Mode | GitHub access and installation |
| --- | --- |
| Offline | No update requests, downloads or installs. Switching back cancels update work and clears prepared updates. |
| Manual | Click **Check** to contact GitHub. You decide when to install. |
| Auto-Check | Check daily and notify you. Downloads require your action. |
| Auto-Install | Check daily, download and verify updates, then install when idle or on quit. |

Only the two automatic modes schedule background checks. GitHub receives normal connection metadata when
you enable and use the updater. CCX never includes your captures or clipboard data in update requests.
For manual replacement, quit CCX and install the [latest release](https://github.com/gh-csteix/ccx/releases/latest)
in Applications. See [Update verification](SECURITY.md#update-verification) for the checks applied before installation.

## Keyboard shortcuts

### Menu bar and global shortcuts

Change `⌃⌘X` in **Settings → Snip Shortcut**. Under **More Shortcuts**, optionally assign global shortcuts for
Delayed Snip, Quick OCR, Pin from Clipboard, Start/Stop Recording, Toggle All Pins and Unlock Click-Through.

| In the CCX menu | Action |
| --- | --- |
| Left- or right-click the menu bar icon | Open or close the menu |
| `⌘V` | Pin from the clipboard when there is no recording session |
| `⇧⌘T` | Reopen the latest closed pin. Also works on pins. Up to five are kept within memory limits. |
| `⌘,` | Open Settings |
| `Esc` or `⌘W` | Dismiss the menu or a CCX settings, setup or release notes window |
| `⌘Q` | Request quit. CCX prompts for active or unsaved recordings and blocks quit during scrolling capture, export, saving or finalization. |

### Smart Snip

| When | Keys and actions |
| --- | --- |
| Hovering | Tap `Shift` to cycle HEX, RGB and HSL. Press `C` or `⌘C` to copy the color. Press `R` to recall the previous region on this display. |
| Dragging | Hold `Shift` to constrain a square or `Space` to move the selection origin. |
| Selected | Arrow keys move the selection or annotation. Add `⌥` to resize the region or `Shift` for 10-point steps. |
| Finishing | `Return` pins, `⌘C` copies, `⌘S` opens Save As and `⇧⌘S` saves immediately. |
| Switching tools | `T` runs OCR, `D` delays a new capture, `L` starts scroll capture and `R` opens recording for the same region. |
| Cancelling | `Esc` backs out of help, text editing, a drag or a tool before cancelling. `⌘W` cancels the snip. |

**Annotations** work on snips and image pins. Press `1` rectangle, `2` ellipse, `3` arrow, `4` pen,
`5` highlighter, `6` mosaic or blur, `7` text or `8` step counter. Press `V` to select or move.
Use `[` and `]` for size, `⌘Z` and `⇧⌘Z` for undo and redo, `⌘D` to duplicate and `Delete` to remove a selection.

### Scroll Capture

The document keeps keyboard focus while you scroll. A plain `Esc` cancels even then. Focus the capture
controls to use the keys below. They take focus automatically at the bottom or height limit.

| Keys | Action |
| --- | --- |
| `Space` | Start or pause automatic scrolling |
| `Return`, `⌘C` or `T` | Finish and pin, copy or recognize text |
| `⌘S` or `⇧⌘S` | Save As or Quick Save |
| `Esc` or `⌘W` | Cancel |

### Floating pins

Right-click a pin for thumbnail and click-through controls. Use **Unlock Click-Through** from the CCX menu
to make pins interactive again.

| Keys or gesture | Action |
| --- | --- |
| `E`, `Space` or double-click an image | Open the annotation toolbar. Press `E` or `Space` to finish. A number selects a tool directly. `T` runs OCR. |
| `E` or `T` on text | Toggle text selection. Use `⌘A` to select all and `⌘C` to copy. |
| Pinch, scroll or `+` / `-` | Zoom. `⌘+` and `⌘-` also work. Scroll over a drawing tool to adjust thickness. |
| `⌥` or `⌃` with scroll | Adjust opacity |
| `0` or `⌘0` | Reset zoom. Add `Shift` to reset all transforms and opacity. |
| `R` or `⇧R` | Rotate clockwise or counterclockwise by 90° |
| `H` or `V` outside annotation | Flip horizontally or vertically |
| Arrows | Move the pin. Hold `Shift` for 10-point steps. |
| `⌘C`, `⌘D` | Copy or duplicate the pin. The active editor can act on the selection instead. |
| `⌘S` or `⇧⌘S` | Save As or Quick Save PNG |
| `Esc` | Exit help, text selection or the active edit before closing the pin. Unsaved annotations can prompt for a decision. |
| `⌘W` | Commit pending annotations and close. You can also hover over a pin and click its top-left close button. |

### Screen recording

| Phase | Controls |
| --- | --- |
| Ready | Arrows move the region. `⌥` with arrows resizes it. `⌘A` selects the display. `S` or the Snip shortcut returns to the same selection. |
| Start | `Return` or `Space` starts recording or skips the optional three-second countdown. `Esc` cancels a border adjustment first. |
| Recording or paused | Use the recording controls or CCX menu to pause, resume, stop or discard. The optional global Record shortcut stops recording. Keyboard focus stays in the recorded app. |
| Completed | `Return` or `⇧⌘S` saves immediately. `⌘R` saves and reveals in Finder. `⌘C` copies the file. `⌘S` opens Save As. Cancelling the dialog keeps the recording available. |

Pausing suspends microphone capture. Discarding after two seconds of recording, during finalization or after
completion requires confirmation. In the completed controls, `Esc` or `⌘W` requests discard.

## Building from source

Use Xcode 26 or later with Swift 6, the macOS 26+ SDK and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
The local checks use Python 3. Run commands from the repository root. Enable the Git checks once per clone with
`git config core.hooksPath .githooks`.

| Goal | Command |
| --- | --- |
| Verify documentation and release history locally | `python3 scripts/check-docs.py` |
| Check secrets, scripts, docs, diffs and all five packages | `./scripts/verify-all.sh` |
| Also build Release and run the host tests | `./scripts/verify-all.sh --build` |
| Compile Release without restarting CCX or changing the build number | `./scripts/build-and-run.sh --release --build-only --no-bump` |
| Install and launch a local Release build | `./scripts/build-and-run.sh --release` |

The install command quits running CCX and replaces `/Applications/CCX.app`. Save work first.
`--no-install` still relaunches the app. `--build-only` still advances the build unless paired with `--no-bump`.

See [AGENTS.md](AGENTS.md) for package tests and versioning, [local signing settings](Config/LocalSigning.xcconfig.example)
for identity configuration and [release packaging](SECURITY.md#release-packaging) for signed distribution.

## License

Copyright © 2026 Zhichao Li. All rights reserved.
