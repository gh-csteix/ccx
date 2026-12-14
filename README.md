# CCX

**Control · Command · X** (`⌃⌘X`) — A fast, native Swift 6 macOS menu bar utility focused strictly on three core workflows: **Capture**, **Pin**, and **Record**.

- **100% Native macOS**: Built with Swift 6, AppKit, SwiftUI, ScreenCaptureKit, Metal/CoreImage, AVFoundation/VideoToolbox, Apple Vision, Compression, CryptoKit, and Security — zero Electron, zero third-party runtime dependencies.
- **Offline by default.** CCX processes screen content, recordings and OCR locally without accounts, analytics or telemetry. You can enable verified GitHub updates in Settings.
- **Universal Binary**: Supports macOS 15.0 Sequoia and later on both Apple Silicon (`arm64`) and Intel (`x86_64`) Macs.
- **English & Simplified Chinese (Auto + Live Switch)**: Follows macOS **System Settings → Language & Region** automatically (`en` and `zh-Hans`, falling back to English), or switch live in **Settings → Language** without restarting.

---

## Core Features

### 1. Capture (Smart Snip, Scroll Capture & Annotations)
- **Instant Smart Auto-Detection (`⌃⌘X` & Optional Hotkeys)**: Freezes all displays via ScreenCaptureKit and automatically highlights windows and UI elements with non-blocking, per-PID adaptive Accessibility queries. Customize your global Snip shortcut and optional global shortcuts (**Delayed Snip**, **Quick OCR**, **Pin from Clipboard**, **Start/Stop Recording**, **Toggle All Pins**, **Unlock Click-Through**) anytime in **Settings** with real-time macOS system, reserved-shortcut, and internal conflict detection.
- **Delayed Snip (`3s` / `5s` / `10s`)**: Capture hover menus, tooltips, and transient popovers using a non-activating floating Liquid Glass countdown HUD via the Smart Snip toolbar (`⏱ 3s` / `D`, right-click cycles presets, preserving your selected region on recapture), the menu bar popover's quick bar, or the optional global **Delayed Snip** hotkey.
- **GPU Pixel Magnifier & Color Picker**: 120Hz GPU-composited pixel loupe with Retina HiDPI / Display P3 support and one-key color copy (`HEX`, `RGB`, `HSL`).
- **Non-Destructive Annotations**: Rectangle, ellipse, arrow, freehand pen, highlighter, inline text, auto-incrementing step counters, and active-ROI live GPU mosaic/blur with a cursor-anchored dark smoked Liquid Glass floating toolbar (zero stray focus rings), cached zoom-scaled brush cursors (`[` / `]`), undo/redo, progressive `Esc`, and a `?` Liquid Glass shortcut cheat sheet.
- **Scrolling Capture (`L`)**: Captures tall pages and documents with live preview, non-key HUD presentation (preserving document keyboard scrolling, with global `Esc` cancellation and automatic HUD focus on bottom/limit reached), pre-copy unchanged-frame rejection, pooled BGRA buffers, sticky header/sidebar detection, automatic right-edge dynamic scrollbar removal, manual or auto-scroll, and memory-bounded stitching inside a dark smoked Liquid Glass HUD.
- **Fast Local OCR & QR/2D Barcode Detection (`T`)**: On-device Apple Vision Rev 3 recognition (`zh-Hans`, `zh-Hant`, `en-US` unified CJK+Latin model for fast cold starts) with single-pass batched text + QR/2D barcode scanning (skipping eager barcode scans on ultra-tall scroll captures `>3200px` or `>3:1` aspect ratio, with text-only fallback), spatial layout reconstruction (rows, `2.5×` column tab spacing, paragraphs, tight CJK spacing), context-aware full-width→ASCII punctuation normalization for code, logs, URLs, and non-CJK brackets (while preserving CJK prose punctuation), and a persistent spinning progress toast replaced on completion with a concise copied-to-clipboard notice.

### 2. Pin (Always-on-Top Floating Windows)
- **Float Across Spaces & Full-Screen Apps**: Pin snips, clipboard images, HEX color swatches, or text snippets as crisp floating `NSPanel`s with automatic screen rescue if a monitor disconnects.
- **Interactive Controls, Hover Close & Selectable Text**: Smooth GPU-accelerated zoom (including background trackpad pinch-to-zoom without zooming the underlying app when Accessibility is granted, plus diagonal-tolerant two-finger scroll), lazy top-left Liquid Glass hover `×` close button across image/text/color/thumbnail pins (one click closes even from background), 90° rotation, horizontal/vertical flip, opacity adjustment (`⌥+Scroll`, including on selectable text pins), thumbnail collapse, click-through mode (with legible outline and badge even at low opacity), inline re-editable annotations on image pins (with dark smoked Liquid Glass toolbar separating `✓` Done Editing from `×` Close Pin `⌘W`, progressive `Esc` discard confirmation, and automatic commit on `⌘W`), read-only text selection mode on text pins (`E` / `T` / context menu), mode-aware context menus and contextual `?` shortcut cheat sheets, and quick LIFO reopening of recently closed pins (`⇧⌘T` on pins or in the menu bar popover, backed by a memory-bounded 5-item FIFO eviction buffer).
- **Recent Snips and privacy.** Large snips reopen from small, validated previews. Copies, pins, OCR and exports use the original. Choose **Keep Last 20**, **Clear After 24h**, **Clear on Quit** or **Don't Save**. The 24-hour policy schedules the next expiration and rechecks after wake or a clock change. No history timer runs while the list is empty.

### 3. Record (Screen Recording — MP4, MOV & GIF)
- **Hardware-Accelerated Video & Streaming GIF89a**: Record any region or full display to `MP4` (H.264), `MOV` (HEVC), or zero-dependency streaming `GIF89a` backed by an unlinked `F_NOCACHE` `0600` spool file (keeping finalization peak memory bounded and cancellation/error handling responsive) with a dark smoked Liquid Glass HUD that resigns key focus during active capture (never stealing keyboard input from the recorded app, with double-click position reset), symmetric **Ready ↔ Smart Snip** quick switching preserving the exact selected region (`S`, toolbar Snip button, or global Snip hotkey), optional 3-second countdown (`Return` / `Space` or **Start Now** button skips straight into recording), adjustable recording border (with live `Shift` 1:1 / `Move` badges), and live menu bar countdown/timer.
- **Dual Audio, Live Mic Meter & Pause/Resume**: Optional system audio and microphone narration with real-time vDSP-accelerated mixing, live HUD microphone RMS meter, true pause/resume timeline offsetting (releasing microphone capture while paused so the macOS mic indicator turns off and Bluetooth headsets exit HFP/SCO), graceful microphone fallback, and partial-recording salvage on display disconnect.
- **Dedicated Recordings Folder**: Saves recordings by default to `~/Movies/CCX` (configurable in **Settings** and independent from PNG save locations), with quick-open access from the menu bar popover's **Record** tile and Settings.
- **Non-Destructive Output & Discard Guards**: Completed recording toolbar with one-click Save (`⌘S`), Reveal in Finder (`⌘R`), Quick Save (`Return` / `⇧⌘S`), and Copy File (`⌘C`). Cancelling the Save As dialog preserves the temporary recording and restores the Completed HUD; discarding a recording once `>= 2s` has been captured, while finalizing, or in the Completed state prompts for confirmation (pausing active capture first).

---

## Installation

1. Download the latest `CCX-<version>-macOS-universal.dmg` (or `.zip`).
2. Open the disk image and drag **CCX.app** into **Applications**.
3. Launch **CCX** from `/Applications` or Spotlight.

> **Menu Bar App**: CCX runs in the macOS menu bar with no Dock icon. If CCX is already running, opening `CCX.app` again from `/Applications` or Spotlight brings up the Setup Guide (if permissions are still needed) or opens the menu bar popover.

### Verified In-App Updates

- **Settings → Updates** defaults to **Offline**, including on the first upgrade from earlier versions. Release notes are built into the app. To allow GitHub requests, choose **Manual** and click **Check**, or select **Auto-Check** for daily metadata checks. **Auto-Install** also stages verified releases and installs them at idle or on quit. Switching to **Offline** cancels active checks and downloads and clears prepared updates.
- **End-to-End Cryptographic Trust Chain**:
  - Checks for updates at `lizhichaox/ccx`. During the repository transfer, the updater accepts HTTPS release paths for `lizhichaox/ccx` and `gh-csteix/ccx`. API redirects are limited to the latest release under those names or the same repository ID (`1467289876`). Asset and manifest requests cannot redirect to the API host.
  - Verifies `SHA256SUMS.txt` using optional fail-closed offline Ed25519 manifest signatures (`SHA256SUMS.txt.sig` via `CryptoKit` `Curve25519`, pinned at build time via `Info.plist` `CCXManifestSigningPublicKey` / `$(CCX_MANIFEST_SIGNING_PUBLIC_KEY)`) prior to downloading the `.zip` archive, followed by streaming SHA-256 verification.
  - Pre-validates `.zip` archives before extraction (strict extra-field allowlist blocking `0x7075` and ZIP64, sorted disjoint Local File Header spans with zero unvalidated slack bytes, APFS NFC/NFD and case-insensitive duplicate path checks, symlink/traversal/setuid checks, and bounded 64 KB streaming DEFLATE bomb verification via Apple `Compression`).
  - Validates the extracted `.app` bundle via Apple's `Security` framework (`SecStaticCodeCheckValidity`): Developer ID certificate chain, matching Bundle ID and Team ID, Hardened Runtime, strict entitlements allowlist (`com.apple.security.device.audio-input` and `com.apple.security.app-sandbox = false` only), trusted secure timestamp, certificate revocation checks (fail-closed when revoked, offline-tolerant when unreachable), and Apple Notarization.
  - Runs the detached atomic swap helper with a minimal sanitized environment and positional arguments only, verifying staged bundle ownership (`-O`) and `codesign --verify --deep --strict -R` against the strengthened Developer ID requirement (including expected `CFBundleShortVersionString` and forbidden debug/escape entitlement exclusions) after process exit and before swapping into place.

---

## Permissions & Privacy

CCX requests only the macOS permissions required for its three core features:

| Permission | Required? | Purpose |
| --- | --- | --- |
| **Screen & System Audio Recording** | Required | Capturing screenshots, scrolling captures, screen recordings, and optional system audio. Relaunch CCX after granting for the first time. |
| **Accessibility** | Optional | Fine-grained UI element auto-detection during Smart Snip, automatic scrolling during Scroll Capture, and swallowing background trackpad pinch-to-zoom over floating pins so underlying apps are not zoomed. |
| **Microphone** | Optional | Voice narration when microphone recording is enabled. |

- CCX has no built-in telemetry or crash reporting and never sends screen content, OCR text, clipboard contents or recordings to an update server. Operating system diagnostics and user-selected third-party services have their own settings.
- **Offline** blocks CCX update requests. Enabling updates allows HTTPS requests to GitHub Releases. As with other connections, the service can see network metadata including your IP address. There is no background update task in Offline or Manual mode.
- CCX requests **current Mac only** for clipboard writes, including OCR, selections, annotations, colors and recording files. **Private Clipboard** is on by default. Its markers ask compatible history apps to skip a copy. Apps with local pasteboard access can ignore them. Opening the menu checks external clipboard types without fetching text, image data or file paths. HEX colors are recognized when you pin.
- Quick Save defaults to **Pictures** for PNGs and **Movies/CCX** for recordings. It skips network shares, symlinks and recognized cloud locations. **Save As** still writes to your chosen destination, including a shared or synced folder. A third-party sync or backup service can also copy ordinary local files.
- **Keep Last 20** and **Clear After 24h** use a private cache at `~/Library/Caches/com.lizhichaox.ccx/RecentSnips` (`0700` directory, `0600` files). **Clear on Quit** keeps snip history in memory. **Don't Save** disables it. Clearing history also removes its previews. Exports you saved separately remain in place.

---

## Keyboard Shortcuts

### Global & Menu Bar
| Shortcut | Action |
| --- | --- |
| `⌃⌘X` | Start Smart Snip (customizable in **Settings → Snip Shortcut**, plus optional global hotkeys under **More Shortcuts**) |
| Click menu bar icon | Open / close CCX popover (left or right click) |
| `⌘V` | Pin from clipboard (when popover is open) |
| `⇧⌘T` | Reopen most recently closed pin (LIFO, 5-item FIFO eviction buffer; works in popover and on pins) |
| `⌘,` | Open Settings (when popover is open) |
| `Esc` / `⌘W` | Dismiss popover, Settings, Setup Guide, or Release Notes |
| `⌘Q` | Quit CCX (from popover, Settings, Setup Guide, or Release Notes; confirms if recording or export is active) |

### Smart Snip Overlay
| Shortcut | Action |
| --- | --- |
| `?` | Toggle Liquid Glass keyboard shortcut cheat sheet |
| `Shift` tap (while hovering) | Cycle magnifier color format (`HEX` → `RGB` → `HSL`) |
| `C` (while hovering) | Copy pixel color under cursor |
| `R` (while hovering) | Recall previous selection on this display |
| Drag (`Shift` / hold `Space`) | Select region (constrain square / move origin) |
| `← ↑ → ↓` (`Shift` = 10pt) | Nudge selection or selected annotation |
| `⌥` + `← ↑ → ↓` (`Shift` = 10pt) | Resize selection edges |
| `⌘A` | Select entire display |
| `1`–`8` / `V` | Select annotation tool / select-move tool (`[` / `]` adjusts brush/stroke or text size) |
| `⌘Z` / `⇧⌘Z` | Undo / redo annotation |
| `⌘D` / `Delete` | Duplicate / delete selected annotation |
| `Return` | Finish and Pin |
| `⌘C` | Copy to clipboard |
| `⌘S` / `⇧⌘S` | Save PNG dialog / Quick Save PNG |
| `T` | Extract and copy text / QR code (OCR) |
| `D` | Start Delayed Snip (`3s`/`5s`/`10s`, right-click toolbar `⏱` button to cycle) preserving the selected region |
| `L` | Start Scrolling Capture for selected region |
| `R` (with selection) | Start Screen Recording for selected region |
| `Esc` / `⌘W` | Progressive `Esc`: dismiss cheat sheet → exit inline text → cancel drag/tool → cancel overlay (`⌘W` cancels overlay) |

### Scrolling Capture
*Shortcuts below apply when the Scrolling Capture HUD is focused (focus is acquired automatically when reaching the bottom or height limit); unmodified `Esc` also cancels while manually scrolling.*

| Shortcut | Action |
| --- | --- |
| `Space` | Start / pause Auto-Scroll |
| `Return` | Finish and Pin |
| `⌘C` | Finish and Copy |
| `⌘S` / `⇧⌘S` | Save PNG dialog / Quick Save PNG |
| `T` | Extract and copy text / QR code (OCR) |
| `Esc` / `⌘W` | Cancel scrolling capture |

### Floating Pins
| Shortcut | Action |
| --- | --- |
| `?` | Toggle contextual Liquid Glass keyboard shortcut cheat sheet (adapts to image, annotating, text, or color pin) |
| `E` / `Space` / Double-click | Toggle inline annotation toolbar on image pins (also via bottom-right hover button or **Show Toolbar** at top of right-click menu) |
| `E` / `T` (text pin) | Toggle read-only selectable text copy mode (`⌘A` / `⌘C` copies selection; `Esc` exits selection before closing) |
| `1`–`8` | Open inline annotation toolbar directly with that drawing tool (`[` / `]` adjusts stroke or font size while annotating) |
| `T` (image pin) | Extract and copy text / QR code (OCR) |
| `⇧⌘T` | Reopen most recently closed pin (LIFO reopen, 5-item FIFO eviction buffer) |
| Hover top-left `×` | One-click close pin (works even when CCX is in the background; `⇧⌘T` reopens) |
| Scroll wheel / trackpad | Zoom in / out (including background trackpad pinch; `⌥` or `⌃` + Scroll adjusts opacity) |
| `+` / `-` (`⌘+` / `⌘-`) | Zoom in / out |
| `0` / `⌘0` | Reset zoom to 100% |
| `⇧0` / `⇧⌘0` | Reset all transforms (zoom, rotation, flip, opacity) |
| `R` / `⇧R` | Rotate 90° clockwise / counter-clockwise |
| `H` / `V` | Flip horizontal / vertical |
| `← ↑ → ↓` (`Shift` = 10pt) | Nudge floating pin |
| `⌘C` | Copy pin content (or selected text when text selection mode is active) |
| `⌘D` | Duplicate pin (or duplicate selected annotation while annotating) |
| `⌘S` / `⇧⌘S` | Save PNG dialog / Quick Save PNG |
| `Esc` | Progressive `Esc`: dismiss cheat sheet → exit text selection / inline text → cancel active drag → exit drawing tool → confirm commit/discard if annotated (or close toolbar if clean) → close pin |
| `⌘W` | Close pin (automatically commits any pending inline annotations first) |

### Screen Recording
*During **Recording / Paused**, CCX resigns HUD key focus so all keyboard input stays in the recorded app; use the HUD buttons, menu bar controls, or the optional global Start/Stop Recording hotkey in Settings.*

| Phase | Controls & Shortcuts |
| --- | --- |
| **Ready / Countdown** | `Return` or `Space`: Start recording (or skip active `3s` countdown immediately) · `S`, toolbar Snip button, or Snip hotkey (Ready): Switch back to Smart Snip (same region) · `← ↑ → ↓` / `⌥` + Arrows: Nudge / resize · `⌘A`: Full display · `Esc` / `⌘W`: Cancel immediately |
| **Recording / Paused** | HUD buttons or menu bar popover: Pause / resume, Stop & finalize, or Discard (pauses capture before prompting confirmation once `>= 2s` recorded) · Optional global **Record** hotkey stops recording from any app |
| **Completed** | `Return` or `⇧⌘S`: Quick Save · `⌘C`: Copy file · `⌘S`: Save As dialog (Cancel preserves recording & restores HUD) · `⌘R`: Save & Reveal in Finder · `Esc` / `⌘W`: Discard (with confirmation) |

---

## Building from Source

### Requirements
- macOS 15.0+ runtime; **Xcode 26+** (Swift 6, macOS 26+ SDK) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) to build from source.

### Local Development Build & Launch
```bash
# Auto-detects your Developer ID Application or Apple Development signing identity
# (or copy Config/LocalSigning.xcconfig.example), builds CCX.app, installs to
# /Applications/CCX.app, and launches via LaunchServices:
./scripts/build-and-run.sh

# Optional flags:
./scripts/build-and-run.sh --build-only --no-bump
```

### Running Unit Tests
```bash
# One-command local verification (secret check, shell lint, git diff check, and all 5 SwiftPM test suites):
./scripts/verify-all.sh

# Include Release build compilation and host app unit tests (CCXTests):
./scripts/verify-all.sh --build

# Or run each SwiftPM package suite individually:
for pkg in CCXCore CCXAnnotate CCXCapture CCXPin CCXRecord; do
  swift test --package-path "Packages/$pkg"
done
```

### Local Git Hooks
Enable the repository's `pre-commit` and `pre-push` secret/local-config checks once per clone with `git config core.hooksPath .githooks`.
See [SECURITY.md](SECURITY.md) for details on what the hooks verify and how to run `./scripts/check-secrets.sh --all`.

### Public Release Packaging (Universal Binary + Hardened Runtime)
```bash
# Bump version in project.yml when preparing a release:
./scripts/bump-version.sh patch

# Build signed Universal Binary (arm64 + x86_64), verify dylibs/codesign/entitlements,
# and emit dist/CCX-<version>-macOS-universal.{dmg,zip} + dist/SHA256SUMS.txt:
./scripts/package-release.sh

# Optional: notarize, staple, re-verify codesign, and fail-closed spctl using keychain profile or 0600 .env:
./scripts/package-release.sh --notarize "CCX-Notary"
./scripts/package-release.sh --notarize-env

# Optional: pin CCX_MANIFEST_SIGNING_PUBLIC_KEY in untracked Config/LocalSigning.xcconfig
# and emit an offline Ed25519 signature (dist/SHA256SUMS.txt.sig) using a 0600/0400 local key
# (package-release.sh fails closed if the keypair does not match Info.plist):
./scripts/package-release.sh --notarize-env --sign-manifest-key ~/.config/ccx/release-ed25519.pem
```

---

## License

Copyright © 2026 Zhichao Li. All rights reserved.
