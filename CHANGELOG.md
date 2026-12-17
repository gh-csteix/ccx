# Changelog

Entries describe each version at the time of the change. See the [user guide](README.md) for current
shortcuts and defaults, [security and privacy](SECURITY.md) for data handling and
[ReleaseNotes.json](App/Resources/ReleaseNotes.json) for the bilingual notes bundled with CCX.

## [0.13.8] - 2026-12-17

### Fixed

- Smart window detection, hover highlighting, and adaptive rounded-corner occlusion ignore windows marked `kCGWindowSharingNone` (omitted from screen capture by WindowServer), letting hover pass through to visible windows underneath. Tier 2 Accessibility sub-element targeting suppresses probes behind same-process non-shareable windows, and live silhouette validation rejects windows that opt out mid-snip.
- Scroll Capture now propagates the Display P3 output color space into Frame 2+ crops and scrollbar-cleaned slices to eliminate wide-gamut color seams, stops `SCStream` and drains the BGRA buffer pool immediately upon hitting the height limit (including during startup), and ignores late startup or stream errors once export has started.
- Shift-constrained square selections and annotations choose the inward direction with available room so drawing or resizing along `maxX` or `maxY` bounds no longer collapses to zero size; display matching handles inclusive `maxX`/`maxY` boundaries, and switching annotation tools cancels any in-flight drag.
- Thumbnail pins no longer keep trackpad pinch monitors or the optional `CGEventTap` active when no interactive pin is visible, releasing active pinch sessions immediately on collapse.
- Pin and recording confirmation dialogs stay focused without stray interaction: pin panels disable `worksWhenModal` during "Discard Annotations?", recording finalization no longer steals focus from "Discard Recording?", confirming discard restores focus to the previous app, display loss during recording startup cancels immediately, and rapid pause/resume toggles coalesce redundant stream configuration updates.
- Cancelled or timed-out live Screen Recording probes preserve existing permission verification state instead of poisoning it to denied; the Release Notes update banner's Retry button re-runs an update check when checking failed; copying an expired snip from the menu bar reports `.unavailable`; 24-hour history prunes before syncing the popover; Settings fallback confirmation alerts use `[.canJoinAllSpaces, .fullScreenAuxiliary]`; and `CCXL10n` caches resolved `.lproj` bundles.

## [0.13.7] - 2026-12-14

This public release includes the changes from local test builds 0.13.4 through 0.13.6.
When upgrading from 0.13.3, choose **Settings → Updates → Manual** to check for future updates on demand.

### Improved

- Release builds omit test coverage counters and strip local source and object paths before signing.
  Coverage remains available in the host test run.
- The Resource Usage guide now describes the selected history policy and update schedule.
  It shows measured memory and cache sizes separately from the explanation of background activity.
- When enabled, update checks and release links go directly to `gh-csteix/ccx`.
  Links from the previous repository and redirects to the same repository ID still work.

## [0.13.6] - 2026-12-14

### Privacy

- Updates now default to **Offline** on first launch and when migrating legacy preferences.
  Choose **Manual** to check GitHub on demand or an automatic mode for daily checks.
  Switching back to Offline cancels pending update work. Release notes remain available offline.
- Copies stay on this Mac, including OCR results, selected text and recording files.
  Private Clipboard markers default on. The menu defers reading external content until you request a pin.
- Quick Save defaults to Pictures for snips and Movies/CCX for recordings. Remembered folders and clipboard
  file imports skip network mounts, known cloud roots, placeholders and symlinks. Save As honors your choice.
- Saved PNGs and recordings use owner-only permissions on supporting volumes, including when replacing a file.
  Capture logs omit geometry, window IDs, timing and raw error descriptions.

### Performance and reliability

- Recent Snips restores large captures from validated local previews. Copy, pin, OCR and export use the originals.
- The 24-hour policy schedules the next expiration and rechecks after wake or clock changes.
  Opening the menu no longer triggers routine scans of temporary recording files.
- Earlier originals survive captures during startup, failed index writes and memory pressure from new images.

## [0.13.5] - 2026-12-14

### Improved

- Large snips and image pins publish clipboard formats immediately and encode PNG in the background. Recent Snips shares that encode and releases queued images as they leave history. An immediate paste can still wait for encoding.
- Closing a large pin or finishing annotations moves PNG compaction off the main thread. Pins can reopen while compression is pending.
- Interactive capture gives other displays 1.5 seconds to finish once the pointer or selection display has been captured. Late frames cannot reopen an overlay.
- Memory pressure releases rebuildable rendering caches while preserving the last selection.

## [0.13.4] - 2026-12-14

### Fixed

- MP4 and MOV recordings preserve the static interval after the final screen update.
- Recent Snips reports missing originals instead of exporting a cropped preview.
- OCR and recording exports preserve newer clipboard writes. Failed copies no longer report success, and recordings remain available for Save As.
- Temporary clipboard recordings expire independently of screenshot history under the 24-hour policy.

## [0.13.3] - 2026-12-12

### Improved

- In-app updates now recognize CCX releases at both `lizhichaox/ccx` and `gh-csteix/ccx`, including GitHub redirects to the same repository ID. Manifest signature, archive, and Developer ID checks remain in place.
- Older builds can reject the repository redirect. If affected, quit CCX and replace the copy in Applications
  with the universal build from [CCX releases](https://github.com/gh-csteix/ccx/releases/latest).

## [0.13.2] - 2026-12-10

### Fixed

- Switching from an annotated snip to Scroll Capture, recording, or a delayed snip now shows the discard prompt on the selected display. Cancel keeps the annotations. Pressing the global Snip shortcut again exits an interactive capture even if its overlay lost keyboard focus.
- Scroll Capture now joins frames inside their overlap to prevent bottom floating controls from repeating. It preserves rows when scrolling from dense text into whitespace and when neighboring rows in a low-contrast photo look nearly identical.
- Screenshot overlays yield to open dialogs and recover after a screen capture timeout. Cancelling a recording save retry returns to the completed recording. When there is no recording HUD, CCX asks before discarding the file.

## [0.13.1] - 2026-12-08

### Improved
- **Automatic Right-Edge Scrollbar Removal in Scroll Capture (`CCXCapture`)**:
  - Added `ScrollScrollbarCleaner` integrated into `ScrollImageStitcher` to detect dynamic right-edge macOS scrollbar thumbs (both overlay and classic styles) via motion-inconsistency against verified upward scroll deltas (`dy`), vertical smoothness, bounded thumb width, and clean left edge separation.
  - Repairs spliced strips and the bottom cap per row using left/right gutter interpolation (with uniform left-track fallback and sticky header/footer boundary respect) while preserving adjacent text and solid-color content.
- **Unified Toolbar Layout & Semantic Consistency (`CCXAnnotate`, `CCXCapture`, `CCXPin`)**:
  - Swapped `Save` and `Pin` across Smart Snip and Scroll Capture toolbars to `[OCR] [Save] [Pin] [Copy] [×]` so `Pin` and `Copy` sit adjacent and `Save` aligns with Scroll Capture.
  - Separated Pin annotation toolbar's `✓ Done Editing (Return)` from a trailing `× Close Pin (⌘W)` action with a hairline divider so the trailing red `×` consistently closes the window (committing annotations like `⌘W`, recoverable via `⇧⌘T`, while preserving progressive `Esc`).
  - Unified hover `×` tooltip to `Close Pin (⌘W)`, added contextual `?` shortcut cheat sheet presets for image-viewing, image-annotating, text, and color pins, made Pin right-click menus mode-aware (`PinPanel+ContextMenu`), and tailored `accessibilityHelp` per pin kind.
- **Recording HUD Ergonomics & Visual Clarity (`CCXRecord`)**:
  - Added a clickable "Start Now" (`play.fill`) button during countdown, tinted `CloseIconButton` `.systemRed` at rest, switched the inactive cursor toggle to `cursorarrow.slash` (with `.systemBlue` active highlight), prevented `.ready` `sizeLabel` collisions with the HUD pill, added live `Shift` 1:1 and `· Move` border badges (`RecordingBorderPanel+Interaction`), supported double-clicking the Recording HUD to reset its custom position, and kept shadow/hover states synced after resize and FPS menu dismissal.
- **Toast Timing, Release Notes Banner & Onboarding Polish (`App`, `CCXCore`)**:
  - Added CJK-weighted reading duration (`effectiveReadingLength`) in `ToastHUD` along with warning tints for `mic.slash` / `display.trianglebadge.exclamationmark` and blue tint for `qrcode.viewfinder`.
  - Extended `ReleaseNotesUpdateBanner` to show `.downloading` progress + Cancel, `.verifying`, `.installing`, and `.failed` retry/GitHub actions, and made the version pill left-clickable to copy the version string.
  - Normalized Settings and Onboarding Step 2 CTA hierarchy to a single primary action per row, and renamed `Unlock Click-Through` consistently in Settings hotkey conflict notices.

### Fixed
- **Smart Snip & Scroll Capture Interaction Safeguards (`CCXAnnotate`, `CCXCapture`)**:
  - Consumed `rightMouseDown` on `AnnotationActionToolbar` and its controls so accidental right-clicks on the toolbar no longer cancel the selection and discard annotations.
  - Overrode `SnipOverlayView.hitTest(_:)` so clicks on the modal `?` shortcut cheat sheet never bleed through onto underlying toolbar buttons.
  - Prioritized `isEditingText` over `selectedItem` when re-editing existing text annotations so toolbar controls, scroll-wheel thickness, and `[` / `]` font sizing stay in sync; enabled `⌘A` full-display selection directly from `.hovering`; generalized discard-annotations confirmation across Scroll, Record, and Delayed Snip transitions; and persisted/synced magnifier color format across displays and sessions.
  - Added a lock-backed global unmodified `Esc` monitor in `ScrollCaptureController` so cancelling works even while manually scrolling the target window, and focused the Scroll HUD (`makeKey()`) automatically when reaching the bottom or height limit.
- **Pin Annotation & Gesture Parity (`CCXPin`)**:
  - Restored key focus (`makeKey()`) on Pin toolbar clicks when CCX is non-key, wired scroll-wheel thickness adjustment over the Pin toolbar (while suppressing scroll-thickness during/after pinch gestures and active drags), forwarded `⌥`/`⌃ + Scroll` opacity adjustments through `PinTextScrollView`, matched inline text field `.aqua`/`.darkAqua` appearance to the sampled background luminance, switched `.mosaic` to `.crosshair`, synced live `Shift` snap via `flagsChanged`, allowed `Space` to close the toolbar, and passed `hasSelectedItem` into progressive `Esc`.
- **Recording Finalizing & App Coordination (`CCXRecord`, `App`)**:
  - Added discard confirmation during `.finalizing` with accurate `"Finalizing …"` / `"Discard Recording"` copy, removed unreachable keyboard hints from non-key `.recording`/`.paused` tooltips, and added `[.canJoinAllSpaces, .fullScreenAuxiliary]` to save-failure alerts.
  - Scoped menu bar popover `Recent Snips → Clear` strictly to recent snips (showing `"Recent Snips Cleared"` without wiping clipboard/pins) while reserving full wipe for Settings' confirmed Clear All History; added `"Clipboard Cleared"` toast, `"Reveal Pin"` in pinned thumbnail context menus, and suppressed redundant `"Already Pinned"` bottom toasts.
  - Synced Delayed Snip duration presets across toolbar, popover, and Settings (`reloadDefaultDurationFromDefaults()`); wired Start/Stop Recording hotkey during `.ready` to start immediately and Menu Bar Snip to switch from `.ready` preserving the selection; focused active `.completed` Recording HUD on conflicting capture triggers; and enabled `⌘Q` in `DismissibleWindow` (Settings, Setup Guide, Release Notes) while respecting shortcut-recording suppression.

## [0.13.0] - 2026-12-08

### Added
- **Delayed Snip (`3s` / `5s` / `10s`) (`CCXCore`, `CCXAnnotate`, `CCXCapture`, `App`)**:
  - Added `DelayedSnipDuration` (`3s`, `5s`, `10s`), `CCXHotKeyAction.delayedSnip`, `ActivityKind.delayedSnipCountdown`, and `DelayedSnipController` with a non-activating dark smoked Liquid Glass countdown HUD (`canBecomeKey = false`, `sharingType = .none`, synchronous hide + 50ms settle delay before capture).
  - Exposed Delayed Snip across three direct entry points: the Smart Snip toolbar's orange `⏱ 3s` button (`D` shortcut, right-click cycles `3s → 5s → 10s`, preserving the exact selected region on recapture), an always-visible quick bar in the menu bar popover (plus live countdown banner and `⏱ Ns` status bar indicator), and an optional global shortcut + duration picker in **Settings → More Shortcuts**.
- **In-App Bilingual Release Notes Viewer (`CCXCore`, `App`)**:
  - Added `ReleaseNotesCatalog` (`App/Resources/ReleaseNotes.json`), `ReleaseNotesWindowController`, and `ReleaseNotesView` accessible directly from the Settings version pill, with lazy load/unload, schema + single-line width validation tests, and zero idle memory retention when closed.
- **In-App Live Chinese/English Language Switcher (`CCXCore`, `App`, `CCXPin`)**:
  - Added `CCXLanguagePreference` (`.system`, `.zhHans`, `.en`) in Settings with zero-restart live refresh across Settings, Menu Bar popover, Setup Guide, Release Notes, Delayed Snip HUD, and open Pins.
- **Hover Close Button (`×`) on Floating Pins (`CCXPin`)**:
  - Generalized `PinHoverCircleButton` (`.annotate` and `.close` styles) and added a lazy top-left Liquid Glass `×` close affordance across image, text, color, and thumbnail pins (`acceptsFirstMouse = true` for one-click background close, compact `20×20` sizing on `72×72` thumbnails and small pins, automatic hide while dragging, annotating, or in click-through mode, and LIFO reopen recovery via `⇧⌘T`).

### Improved
- **Settings Updates 3-Mode Picker & Card Alignment (`App`)**:
  - Consolidated Update preferences into a single 3-mode menu (`Automatic` / `Check Only` / `Manual`) and aligned Card 1 rows cleanly with `FullWidthSegmentedPicker` (`NSSegmentedControl` `.fillProportionally`) so `Language` and `Updates` share an exact trailing width in both `en` and `zh-Hans`.
- **High-Contrast Dark Smoked Liquid Glass on macOS 26+ (`CCXCore`, `CCXPin`)**:
  - Switched dark-tinted surfaces in `CCXLiquidGlassSurface.makeBackgroundView(...)` from `.regular` glass (which washed out to pale gray over light-mode windows and non-key panels) to `.clear` glass paired with a continuous rounded dark smoked scrim inside `contentView`.
  - Added `.darkAqua` appearance, `hasShadow = true`, and resize shadow invalidation to `PinToolbarPanel`, and boosted contrast on `PinHUDView` and `PinHoverCircleButton`.

### Fixed
- **Reliable Trackpad Pinch & Scroll Zoom on Floating Pins (`CCXPin`)**:
  - Added zero-idle-cost `PinMagnifyGestureRouter` (active only while visible interactive pins exist) using two-tier routing: an optional Accessibility-gated session `CGEventTap` that targets the topmost unobstructed pin and swallows the gesture so underlying apps are never zoomed, plus zero-permission AppKit global/local `.magnify` monitors with automatic upgrade and fast in-memory bounding-box rejection.
  - Locked pinch gesture phase sessions (`.began` → `.changed` → `.ended`/`.cancelled`) and zoom anchors on `PinPanel` so shrinking near screen edges never drops out mid-gesture, deduplicated event signatures, suppressed stray `scrollWheel` frames during and 80ms after pinches, relaxed natural diagonal two-finger scroll tolerance (`|Δy| >= 0.5 × |Δx|`), and added `PinTextScrollView` + view-level `magnify(with:)` forwarding for selectable text pins.
- **Scroll Capture `Auto` Pill Icon Alignment (`CCXCapture`)**:
  - Set `imageHugsTitle = true`, centered alignment, zero alignment insets, and removed stray leading whitespace in `ScrollAutoPillButton` so the play/pause icon sits tightly centered beside `Auto`.

## [0.12.1] - 2026-12-07

### Improved
- **Lightweight Resident Memory & Hot-Path Performance (`CCXCore`, `CCXAnnotate`, `CCXCapture`, `CCXPin`, `CCXRecord`, `App`)**:
  - Added non-lazy `MosaicImageCache.clearSharedGPUCaches()` and `AnnotationItem.clearTextMeasureCache()` hooks invoked via `SnipOverlayController.close()`, `PinAnnotationController`, and `SnipCoordinator.purgeCachedResources()` (on Clear History), while evicting full-display blur buffers on ROI entry and preventing 6K cache thrashing.
  - Lazily instantiated floating-pin Liquid Glass auxiliary subviews (`hoverToolbarControl`, `clickThroughBadge`, `hudView`), compressed committed pin `baseImage` bitmaps into compact PNGs while trimming 60-step undo history when idle, pixel-bounded direct-drawn `.text`/`.color` pin `CABackingStore` area for Retina displays, and sliced `PinManager.closeAllPins()` to the retained 5-item FIFO tail before PNG encoding.
  - Cached polyline bounding boxes (`cachedPolylineBounds`), introduced a bounded `ScrollBGRABufferPool` (max 3 buffers) with progressive per-slice `autoreleasepool` release in `ScrollImageStitcher`, eliminated multi-display 120Hz `clearHover()` cursor IPC churn, detached oversized `IOSurface`-backed crops, and applied rounded-window corner masks in-place during annotation baking.
  - Fixed `ClipboardStore.recordAndCopyImage` `changeCount` ordering to restore Pin's zero-decode fast path, skipped redundant `@MainActor` PNG re-decoding on compact images, fixed narrow-tall thumbnail `CGDataProvider` retention, and paused the hourly `clearAfter24Hours` timer when history is empty.
  - Added adaptive per-PID slow-query pacing in `AXQueryWorker` and per-call deadline checks in `AXElementReader`'s single-attribute fallback paths.

### Fixed
- **Zero-Interference Focus, Keyboard, Cursor, Audio & Full-Screen Space Handling (`App`, `CCXCapture`, `CCXPin`, `CCXRecord`)**:
  - Resigned key focus on `RecordingBorderPanel` and `RecordingControlPanel` when entering `.recording`/`.paused`/`.finalizing` so typing and shortcuts (`Space`, `Return`, `Esc`, `⌘W`) always go to the recorded app, hid `RecordingBorderPanel` while Save As is open, and disabled `captureMicrophone` during recording pause so the orange mic indicator turns off and Bluetooth headsets exit HFP/SCO.
  - Paused `ScreenRecordingEngine` and elapsed ticking before showing live recording discard confirmation alerts (preventing self-recorded dialogs), applied `[.canJoinAllSpaces, .fullScreenAuxiliary]` across all confirmation alerts (recording, pin annotation, scroll discard, and termination) to prevent full-screen Space yanks, and restored the previous frontmost app upon dismissal.
  - Fixed `[weak view]` capture in `SnipOverlayController`'s AX completion closure to eliminate off-main-thread `NSView` deallocation risk, switched `ScrollCaptureController` HUD presentation to `orderFrontRegardless()` to preserve document keyboard scrolling, paused pin annotation cursor overrides when non-key, and added `GifRecordingEncoder.onError` + fail-fast `ENOSPC` termination plus deterministic staged-file cleanup on mid-init cancellation.

### Security
- **Privacy Clipboard Boundary, Check-Only Default Updates & Hardened Primitives (`CCXCore`, `App`, `CCXRecord`, `scripts`)**:
  - Skipped third-party `org.nspasteboard.ConcealedType` and `org.nspasteboard.TransientType` clipboard items (e.g., password managers) across `peekPinBadge()`, `readPinPayload()`, `readImage()`, and `cachedClipboardIdentityIfKnown()`, bounded peek string reads to 64 KB UTF-8, and avoided remote-mount UTI probes on extensionless file URLs.
  - Made background update checks metadata-only by default (`AppUpdateManager.automaticallyInstallsUpdates`, default `false`, with an opt-in Settings toggle), wired `CCXManifestSigningPublicKey` (`App/Info.plist` + `project.yml` + `Config/LocalSigning.xcconfig.example`) with fail-closed public/private key verification in `scripts/package-release.sh`, tightened `api.github.com` / `*.githubusercontent.com` URL rules, strengthened post-exit `codesign -R` requirements, added `cleanupUninstalledStagingOnTerminate()`, and included `$TMPDIR/CCXUpdates` recursively in Settings → Resource Usage.
  - Added `O_NOFOLLOW` to `RecordingFileSecurity.openParentDirectory`, `O_CLOEXEC` to remaining `AtomicFileWriter` / `ClipboardImageCodec` opens, `lstat` directory pruning, `StreamingUpdateSessionDelegate.deinit` FD cleanup, UID checks in `SnipHistoryPersistence`, lock-free `PermissionManager.runProcess` termination with `SIGKILL` escalation, 5s timeout on `verifyScreenRecordingLive`, and 24h / `.clearOnQuit` pasteboard recording synchronization.

## [0.12.0] - 2026-12-06

### Added
- **Symmetric Record (`.ready`) ↔ Smart Snip Region Switching (`CCXRecord`, `CCXCapture`, `App`)**: Added instant switching from Screen Recording's Ready phase back to Smart Snip preserving the exact display and selected region via `S`, the Ready HUD's Snip button, or the global Snip hotkey (`RecordingOutcome.switchToSnip`, `SnipCoordinator.startSnip(..., initialSelection:)`, `SnipOverlayView.selectInitialRect`).
- **Host Unit Test Target & Shared Core Primitives (`AppTests`, `CCXCore`, `CCXAnnotate`, `scripts`)**: Added the `CCXTests` host unit-test target (`AppTerminationAndArbiterTests`, `AppRecordingSaveQueueTests`, `AppLocalizationLayoutTests`, `gatherCoverageData: true`) integrated into `./scripts/verify-all.sh --build`, and extracted shared `PrivateFileSecurity`, `CCXLiquidGlassSurface`, `ConcurrencyUtils` (`TeardownBag`, `UncheckedSendableBox`, `withTimeoutRace`), and `AnnotationInteractionEngine`.

### Improved
- **Modular Architecture & Swift 6 Concurrency Hygiene (`App`, `CCXCore`, `CCXAnnotate`, `CCXCapture`, `CCXPin`, `CCXRecord`)**: Decomposed monolithic source files across all five packages and the `App` target into focused submodules (keeping every source file under 800 LOC, removing the legacy `SnipActionToolbar.swift` stub, and eliminating all `nonisolated(unsafe)` declarations via lock-backed `TeardownBag` teardown).
- **On-Device Vision OCR Speed, Accuracy & Progress Feedback (`CCXCore`, `App`, `CCXPin`)**:
  - Eliminated OCR cold-start stalls by disabling `automaticallyDetectsLanguage` so `VNRecognizeTextRequest` uses Vision Rev 3's unified CJK+Latin model (`["zh-Hans", "zh-Hant", "en-US"]`) directly.
  - Batched text and QR/2D barcode detection in a single `VNImageRequestHandler` pass on normal snips (skipping eager barcode scanning on ultra-tall scroll captures `>3200px` or aspect ratio `>3:1`, with text-only retry fallback so barcode errors never fail text OCR).
  - Added context-aware full-width→ASCII punctuation normalization (`normalizeRecognizedPunctuation`) for code, logs, URLs, and non-CJK bracketed spans while preserving CJK prose punctuation, and refined column tab spacing to `2.5×` estimated character width.
  - Replaced competing auto-dismissing OCR notices with a persistent spinning `ToastHUD.showProgress` indicator replaced upon completion by a concise copied-to-clipboard notice.
- **Dark Smoked Liquid Glass HUDs & Focus-Ring Hygiene (`App`, `CCXAnnotate`, `CCXCapture`, `CCXRecord`)**: Unified floating HUDs (`RecordingControlPanel`, `ScrollCapturePanels`, `AnnotationActionToolbar`, and `ToastHUD`) on dark smoked Liquid Glass surfaces (`.darkAqua`, dark glass tint, `0.75pt` white rim) with stronger control contrast, suppressed stray AppKit focus rings (`focusRingType = .none`, `refusesFirstResponder = true`, `initialFirstResponder = nil`), and expanded VoiceOver labels and roles across annotation, scroll, and recording controls.
- **Streaming GIF89a Encoder, Vectorized Audio Mixing & Scroll Capture Fast Paths (`CCXRecord`, `CCXCapture`)**:
  - Replaced ImageIO GIF assembly with a pure-Swift streaming `GIF89a` + LZW encoder (`StreamingGifWriter`, `StreamingGifWriter+LZW`) over an unlinked `F_NOCACHE` `0600` spool (`GifRecordingEncoder+Spool`), keeping peak finalization RAM bounded and cancellation responsive.
  - Vectorized `AudioSampleMixer` and `AudioSampleNormalizer` with `Accelerate` (`vDSP`) and moved `AVAssetWriter` audio appending onto a dedicated `audioQueue` (`VideoRecordingWriter+Audio`).
  - Added pre-copy unchanged-frame fingerprinting and stitcher fast paths in `ScrollFrameBuffer` and `ScrollImageStitcher`, plus freehand `AnnotationCanvasView` VRAM optimizations.

### Fixed
- **Workflow Safety, Pin Ergonomics & Resource Accounting (`App`, `CCXCore`, `CCXAnnotate`, `CCXCapture`, `CCXPin`, `CCXRecord`)**:
  - Wired `ActivityArbiter` quit arbitration across active recordings, scroll captures, save panels, and exports; preserved temporary recordings when cancelling Save As dialogs; added discard confirmations (`>= 2s` recorded or `.completed`) and `Return`/`Space` countdown skipping.
  - Kept click-through pin outlines and badges legible at low opacity, bounded closed-pin PNG memory in the 5-item FIFO reopen buffer, wired active-ROI mosaic and progressive `Esc` into pin annotations, and aligned inline text wrap width and IME/text-pin copy handling.
  - Fixed lazy `RecentSnips` memory accounting, owner-checked clipboard clearing, pasteboard cache retention cleanup, `ResourceUsage` privacy-mode metrics, and mixed QR/caption OCR prioritization.
  - Deferred `AppUpdateManager` signing-identity resolution off `@MainActor` `init()` and cached `AppCodeSignatureVerifier.currentAppSigningIdentity()` for process lifetime, eliminating launch-time main-thread `Security` framework IPC faults (`SecCodeCopySigningInformation`).

### Security
- **Updater Trust Chain, Storage Privacy & Release Script Hardening (`CCXCore`, `App`, `scripts`)**:
  - Added optional fail-closed offline Ed25519 manifest verification (`AppUpdateManifestVerifier` over `SHA256SUMS.txt.sig`), hardened `AppUpdateArchiveValidator` (strict `ditto` extra-field allowlist blocking `0x7075`/ZIP64, disjoint LFH spans with zero slack, APFS NFC/NFD collision checks, 64 KB streaming DEFLATE bomb verification via `Compression`), enforced strict entitlements allowlisting, trusted timestamps, revocation checks with offline tolerance, and Apple Notarization in `AppCodeSignatureVerifier`, and enforced post-exit ownership (`-O`) and `codesign -R` verification in `AppUpdateInstaller`.
  - Migrated private storage and recording staging to fd-anchored `PrivateFileSecurity`, made `Clear on Quit` (`clearOnQuit`) strictly in-memory with zero disk writes, added `org.nspasteboard.ConcealedType` alongside `TransientType` for Private Clipboard, and constrained `PermissionManager.resetTCCPermission(_:)` and `AppRelauncher` to minimal sanitized environments with positional arguments only.
  - Hardened `scripts/package-release.sh`, `scripts/build-and-run.sh`, `scripts/bump-version.sh`, and `scripts/check-secrets.sh` with global cleanup traps, strict SemVer validation, `0600`/`0400` key checks, post-staple `codesign` re-verification, fail-closed `spctl` checks, and optional Ed25519 manifest signing.

## [0.11.0] - 2026-11-28

### Added
- **Optional Multi-Action Global Hotkeys & Direct Quick OCR (`CCXCore`, `CCXCapture`, `App`)**:
  - Added configurable optional global shortcuts in **Settings → More Shortcuts** for **Quick OCR**, **Pin from Clipboard**, **Start/Stop Recording**, **Toggle All Pins**, and **Unlock Click-Through** (`CCXHotKeyAction.optionalActions`), backed by live macOS system, reserved-shortcut, internal duplicate, and running-app conflict detection.
  - Added a direct **Quick OCR** capture mode (`.ocr`, teal highlight & `OCR ·` dimension badge in `SnipOverlayView`) that immediately extracts and copies text or QR/2D barcode payloads upon selection.
- **Spatial OCR Layout Reconstruction & QR/2D Barcode Fallback (`CCXCore`)**: Upgraded on-device Apple Vision `TextRecognizer` (`assembleLayout(from:)`) to reconstruct visual rows, tabular column gaps (`\t`), paragraph breaks (`\n\n`), and tight CJK spacing from normalized bounding boxes, automatically falling back to QR, Aztec, DataMatrix, and PDF417 barcode payload decoding when no readable text is detected.
- **Configurable History Retention & Private Clipboard (`CCXCore`, `App`)**: Added `SnipHistoryRetention` policies (`keep20`, `clearAfter24Hours`, `clearOnQuit`, `disabled`) under **Settings → Storage & Privacy**, plus a **Private Clipboard** toggle marking CCX copies (images, text, and recording files) with `org.nspasteboard.TransientType` so third-party clipboard managers skip indexing them.
- **Selectable Text Mode & Recently-Closed Pin Reopen (`CCXPin`, `App`)**:
  - Added read-only selectable text copy mode on text pins (`E`, `T`, or context menu) with `⌘A` / `⌘C` selection copying that honors **Private Clipboard** and exits cleanly on `Esc`.
  - Added a 5-item FIFO recently-closed pin history buffer (`PinManager.reopenLastClosedPin`) accessible via `⇧⌘T`, the pin context menu, and a **Reopen Closed Pin** control in the menu bar popover, clamping restored frames onto visible screens and clearing click-through.
- **Modal `?` Shortcut Cheat Sheet & Cached Brush Cursors (`CCXAnnotate`, `CCXCapture`, `CCXPin`)**: Added a Liquid Glass `?` keyboard shortcut cheat sheet (`ShortcutCheatSheetView`) across the Smart Snip overlay and floating pins, cached zoom-scaled circular brush cursors (`BrushCursorCache`, `6–96pt` for Pen, Highlighter, and Mosaic), and `[` / `]` stroke-size adjustment shortcuts in `SnipOverlayView`.
- **Recording Countdown & Live Microphone Level Meter (`CCXRecord`)**: Added an optional 3-second pre-record countdown (`RecordingPhase.countdown`, `Esc`-cancellable before capture staging) and a 4-bar live microphone RMS level meter (`MicLevelMeterView` powered by `Accelerate`/`vDSP_rmsqv` in `AudioSampleNormalizer`, throttled during recording and zeroed on pause).

### Improved
- **Redesigned Compact Two-Card Settings UI (`App`)**: Reorganized **Settings** into a compact 2-card layout with refined Light/Dark card styling (`CCXSettingsCardModifier`), keeping core preferences and the primary Snip Shortcut on top while consolidating **More Shortcuts**, **Storage & Privacy**, **Permissions**, and **Resource Usage** into flicker-free accordion sections (`.transition(.identity)`).
- **Cursor-Anchored Snip Toolbar Positioning (`CCXAnnotate`, `CCXCapture`)**: Updated `AnnotationActionToolbar.frame(...)` with cursor-anchored placement (`anchorPoint` + `copyButtonCenterXOffset`) that aligns **Copy** horizontally near the final mouse position on the nearest exterior edge (falling back inside near the cursor when the edge is blocked or distant), tracks arrow-key selection nudges, and remains stationary while annotating.
- **Active-ROI GPU Blur/Mosaic (`CCXAnnotate`, `CCXCapture`)**: Scoped `MosaicImageCache` GPU/CPU blur and pixelation to an active-selection ROI (`setActiveRegion`, automatically falling back to full-image caching above 75% coverage) to lower Retina memory and latency while keeping full-image pixel alignment and an opaque disjoint-ROI fallback.
- **Lazy Disk-Backed Recent Snips Startup (`CCXCore`, `App`)**: Switched persisted `RecentSnips` entries to lazy disk-backed loading (`pixelWidth` / `pixelHeight` metadata and ImageIO thumbnails without decoding full PNG bitmaps into RAM at launch).
- **Disk-Spooled GIF Encoding & Completed Recording Toolbar (`CCXRecord`)**: Upgraded `GifRecordingEncoder` to stream fingerprinted frames sequentially to a private `0600` disk spool file (`4 GiB` spool budget, `O(1)` resident RAM) before assembling the final GIF, and repositioned the **Copy** file button to the trailing right edge of the completed recording toolbar next to **Discard**.

### Security
- **Workflow Arbitration & Hardened Atomic File Operations (`CCXCore`, `App`, `CCXAnnotate`, `CCXRecord`, `scripts`)**:
  - Introduced `ActivityArbiter` (reference-counted RAII `ActivityToken`s and level-triggered conditions) to gate quit and idle silent-update installation consistently across active recordings, save panels, background exports, snips, OCR, pins, and CCX windows.
  - Consolidated POSIX-hardened file operations into `AtomicFileWriter` with trailing-slash normalization, `lstat` / `S_IFREG` source and destination checks, same-file `(st_dev, st_ino)` no-op guards in `moveFileAtomically`, and user-owned symlink-safe private directory pruning.
  - Added active-session guards preventing temporary recording or `.CCX-Rec-*.spool` cleanup while a recording, save dialog, or background export is in flight; added an opaque privacy-preserving fallback in `AnnotationRenderer` so disjoint mosaic ROIs never leak unredacted pixels; hardened `AppUpdater` ZIP extraction (`--norsrc --noextattr --noqtn`, rejecting `__MACOSX/` entries) and `scripts/package-release.sh` (`--norsrc --noextattr`); and added `core.hooksPath` reminders to `scripts/build-and-run.sh` and `scripts/verify-all.sh`.

## [0.10.1] - 2026-11-27

### Improved
- **Adaptive Floating Toolbar Alignment (`CCXAnnotate`, `CCXCapture`, `CCXPin`)**: Updated `AnnotationActionToolbar.frame(...)` so selections wider than the floating toolbar (`600pt` for snip, `536pt` for pin) right-align the toolbar to the selection's right edge—placing primary finish actions directly under the cursor after top-left-to-bottom-right drags and beneath the pin's bottom-right edit button—while narrower selections stay horizontally centered with smooth, jump-free continuity across the width threshold. When the toolbar falls back inside a full-screen or full-height wide selection, it reserves an `8pt` right inner inset to stay clear of the bottom-right resize handle, screen bezel, and hot corner.

## [0.10.0] - 2026-11-26

### Added
- **Menu Bar, Recent Snips & Accessibility Ergonomics (`App`, `CCXCore`)**:
  - Added right-click context menus and VoiceOver actions (`Pin to Screen`, `Copy Image`, `Recognize Text (OCR)`, `Save as PNG…`) on every Recent Snip thumbnail with zero-timer on-demand relative age tooltips (`CCXL10n.relativeAge`).
  - Added `⌘V` inside the open menu bar popover to Pin from Clipboard, accurate `"N hidden"` / `"N 个已隐藏"` pin status labeling, conflict-aware status bar tooltips, `RecordingsFolderRow` inline Reset & context menu (`Open in Finder`, `Copy Folder Path`, `Reset to Default`), `SettingsIdentityHeader` `"Copy Version"` menu, resilient `quickSavePNG` fallback to `NSSavePanel` on write failure, and comprehensive VoiceOver labels/hints across Popover, Settings, and Setup Guide.
- **Smart Snip, Scroll Capture & Annotation Ergonomics (`CCXCapture`, `CCXAnnotate`)**:
  - Implemented progressive `Esc` hierarchy in `SnipOverlayView` (inline text → toolbar drag → in-flight annotation draft/move/resize rollback → exit drawing tool / clear selection → cancel snip).
  - Added live `1:1` (`Shift`), `Move` (`Space`), and red `REC ·` cues on the selection dimension pill (with automatic toolbar-overlap avoidance below the Notch), full inline text editing shortcuts (`⌘A`/`⌘C`/`⌘X`/`⌘V`/`⌘Z`/`⇧⌘Z`/`⌘↩`), live `StrokeSizeHUDView` readout while dragging the slider, subtle `.small`/`.medium`/`.large` slider reference ticks, and bilingual tool/color/mosaic tooltips with shortcuts and modifier hints.
  - Added `ScrollCaptureGuidance.scrollSlower` (after consecutive misaligned frames) and locked `Height limit` HUD states with detailed bilingual tooltips and disabled Auto-Scroll state.
- **Floating Pin & Screen Recording Usability (`CCXPin`, `CCXRecord`)**:
  - Added persistent, non-interactive `PinClickThroughBadgeView` (`Click-Through` / `穿透`, auto-compacting to icon-only on narrow pins), accurate `effectiveZoom` HUD readouts with bound-flash feedback, multi-display seam preservation + notch-safe thumbnail clamping, `[` / `]` inline annotation stroke/font sizing, and native SF Symbol icons + `T` OCR shortcut in the pin context menu.
  - Upgraded Screen Recording with a live `W × H · fps` pre-record dimension pill, mid-drag `Esc` cancellation of active region drags without aborting the session, automatic `.completed` control panel focus with `⌘R` Save & Reveal shortcut, stranded control-panel recovery on display disconnect, and deeper bilingual error diagnosis (preserving outer `AVError` specificity while unwrapping nested POSIX `ENOSPC`/`EACCES`).

### Improved
- **Cohesive Liquid Glass & Visual Elegance (`App`, `CCXAnnotate`, `CCXCapture`, `CCXPin`, `CCXRecord`)**:
  - Unified progressive macOS 26+ `NSGlassEffectView` / `.glassEffect` surfaces and `.continuous` squircle corner clipping across `ToastHUD` (with adaptive 1.15s–2.30s hold duration & multi-display/notch XY clamping), Menu Bar Popover, Settings, Onboarding, `PinHUDView`, `PinHoverToolbarButton`, `AnnotationActionToolbar`, `PixelMagnifierView`, `ScrollCaptureHUDPanel`, and `RecordingHUDPanels`.
  - Upgraded Dark Mode contrast via `CCXBadgePalette.labelColor(for:)`, synced live `AdaptiveCornerRadii` into `AnnotationCanvasView` for 100% WYSIWYG rounded-window annotation clipping, split the `PixelMagnifierView` crosshair into 4 arms leaving the center pixel 100% un-tinted, wrapped pin transforms in atomic `CATransaction`s for flicker-free updates, and added Reduce-Motion-aware micro-animations and GPU-only recording pulse.

### Security
- **In-App Updater & Local Storage Defense-in-Depth (`CCXCore`, `App`, `scripts`, `SECURITY.md`)**:
  - Hardened `AppUpdater` to reject `%2f`/`%5c`/control characters in release URLs, enforce a 5-redirect cap with repo-scoped redirects and `Authorization`/`Cookie` stripping, reject empty `SHA256SUMS.txt`/downloads and conflicting digests, block APFS case-insensitive duplicate ZIP path shadowing and stored-entry size mismatches, bound `/usr/bin/ditto` with a 60s timeout, and enforce anti-downgrade and `preparedUpdate` asset/file revalidation.
  - Hardened `SnipHistoryPersistence` (orphan cleanup even without `index.json`, `fchmod 0600` self-healing on open descriptors, coordinate/timestamp sanitization, `lstat` ownership checks), `ClipboardStore` (`maxPinTextLength = 100_000` zero-copy cap, safe quick-save stems), `PermissionManager.isValidBundleIdentifier`, and exclusive recording moves (`moveRecordingExclusively` via `renamex_np(RENAME_EXCL)`).
  - Hardened `RecordingFileSecurity` (hard-link rejection `st_nlink == 1`), `ScreenRecordingEngine.cancel()` incomplete-file cleanup, `RecordingTimeline` stale pre-pause PTS preservation, `DualAudioMixer` monotonic PTS + `softClip`, `GifRecordingEncoder` dimension/finiteness guards, `SmartElementDetector` coordinate magnitude (`1_000_000`) & bounded AX strings (`<= 256 B`), `ScrollImageStitcher` non-finite MAD crash fix + hard height/pixel ceilings, `AnnotationModels`/`Renderer`/`MosaicImageCache` NaN/Inf/overflow bounds, and `PinLayout` UTF-8+grapheme Zalgo double-cap & oversized-frame OOM guard.
  - Broadened GitHub token detection (`gh[opusr]_`) in `scripts/check-secrets.sh`, added symlink refusal & `--` path guards in `scripts/package-release.sh`, and updated `SECURITY.md` for `0.10.x`.

## [0.9.4] - 2026-11-26

### Fixed
- **Unified TCC Code-Signing Identity & LaunchServices Hygiene (`scripts`)**: Updated `scripts/build-and-run.sh` to prefer a valid `Developer ID Application` certificate (matching release builds with `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`) over `Apple Development`, and added `lsregister -u` cleanup of build/staging `.app` bundles in `scripts/build-and-run.sh` and `scripts/package-release.sh` so switching between local builds, release DMGs, and in-app updates keeps an identical Designated Requirement and never invalidates macOS Screen Recording or Accessibility TCC grants.

### Added
- **Stale Screen Recording TCC Detection & One-Click Recovery (`CCXCore`, `App`)**: Added automatic post-relaunch verification (`SCShareableContent`) to detect stale macOS Screen Recording TCC entries (`csreq` mismatch after switching app signatures), along with a one-click **Reset** action (`tccutil reset`) in both the Setup Guide and **Settings** (with single-line bilingual `en` / `zh-Hans` copy and pixel-width regression tests) that clears stale grants and re-opens System Settings for a clean re-grant.

## [0.9.3] - 2026-11-26

### Added
- **Resource Usage Overview in Settings (`App`, `CCXCore`)**: Added a collapsible **Resource Usage** card in **Settings** displaying live process physical memory (`phys_footprint`), retained snip history & active pin counts, local cache size, and bilingual (`en` / `zh-Hans`) explanations of idle CPU, memory bounds, hardware acceleration, and cache/network behavior—with zero background polling while closed, collapsed, minimized, or occluded.

### Security
- **In-App Updater & Relaunch Hardening (`CCXCore`, `App`)**: Added Local File Header cross-validation, 4 MB Central Directory cap, encryption/ZIP64-extra rejection, and hostOS-independent Unix symlink/setuid checks before ZIP extraction; enabled `kSecCSCheckNestedCode` with verified `kSecCodeInfoPList` cross-checks and repo-scoped `github.com` asset URL validation; moved streaming download file I/O off `OSAllocatedUnfairLock` onto a serial queue; and deferred relaunch / quit-time update swap helpers into `applicationWillTerminate` to eliminate cancellation and relaunch races.
- **File-Descriptor Symlink & TOCTOU Defenses (`CCXRecord`, `CCXCore`, `App`, `scripts`)**: Migrated recording staging/cleanup (`RecordingFileSecurity`) and cache sizing (`AppResourceMonitor`) to fd-anchored `open(O_NOFOLLOW | O_CLOEXEC)` / `fstat` / `fchmod` / `fstatat` / `unlinkat` / `(st_dev, st_ino)` checks; added atomic exclusive-create Quick Save PNG (`renamex_np(RENAME_EXCL)`) and quit-time temp recording cleanup; hardened finite/overflow guards and text/polyline bounds across capture, annotation, pin, and recording pipelines; and hardened build/release/secret-audit scripts with `INT`/`TERM` traps, `plutil` XML entitlement verification, and atomic `SHA256SUMS.txt` generation.

### Improved
- **Lower Idle Memory, GPU VRAM & CPU Usage (`App`, `CCXCore`, `CCXCapture`, `CCXAnnotate`, `CCXPin`, `CCXRecord`)**:
  - Compacted persisted recent snips in memory to lazy PNG-backed `CGImage`s, eliminated duplicate PNG encoding on Copy, cached resolved system language in `CCXL10n`, and pushed SwiftUI observation to leaf views (eliminating 120Hz scroll strip and closed-window re-renders).
  - Detached cropped snips from full-display `IOSurface`s, hid empty overlay/annotation backing stores, converted scroll and recording borders to zero-backing `CALayer`s, accelerated adaptive window-corner masking via `.alphaOnly` + corner-only modulation, and optimized scroll stitching with cached `ColumnProfiles`, `SIMD16` row diffs, exact early-exit, and streaming finalization.
  - Eliminated empty Retina IOSurfaces on `.image` pins (`wantsUpdateLayer`) and collapsed `PinAnnotationOverlayView` on toolbar close, cleared Metal `CIContext` caches in `MosaicImageCache` with unified byte ceilings and zero-copy CPU blur, coalesced zoom shadow invalidations, and used O(1) dirty-rect invalidation during pin annotation drags.
  - Switched MP4/MOV `SCStream` capture to native `420v` NV12 (62.5% less VRAM/bandwidth), throttled paused streams to 1fps, separated dual-audio PTS watermarks & `AudioSampleNormalizer`s (fixing dual-audio drops and converter thrashing), accelerated GIF encoding via pre-copy locked-buffer fingerprinting + `vImageScale_ARGB8888`, removed the global key monitor after `.ready`, and aligned the recording timer to 1 Hz.

## [0.9.2] - 2026-11-25

### Fixed
- Rounded window snips preserve translucent titlebars and sidebars, match the selected display's pixel scale, and discard stale corner masks when a window moves, resizes, or closes before export.
- Pins retain annotations drawn over transparent image backgrounds and translucent window content while preserving rounded window edges. Exported blur and pixelation replace the underlying colors and retain their original alpha.
- The scroll capture HUD refreshes its shadow after resizing.

## [0.9.1] - 2026-11-25

### Improved
- **Distinct Pen & Highlighter Toolbar Icons (`CCXAnnotate`)**: Replaced the visually similar diagonal pen and highlighter glyphs with two unmistakable custom monochrome template `NSImage` silhouettes (`isTemplate = true`, `18×16pt`)—a clean open horizontal S-wave for **Pen** (`.pen`, fallback symbol `scribble`) matching the draw-output grammar of neighboring shape tools, and a broad 38° chisel nib over a thick 4.2pt translucent chisel-cut swath for **Highlighter** (`.highlighter`, fallback symbol `highlighter`)—while keeping the locale-independent `T|` **Text** icon intact and adding unit tests asserting distinct bitmaps, uniform `30pt` pill heights, and byte-identical `en`/`zh-Hans` rendering across `.snip` and `.pin` toolbars.

## [0.9.0] - 2026-11-25

### Added
- **Adaptive Smart Window-Corner Capture (`CCXCapture`)**: Automatically preserves true macOS window and Notification Center overlay card rounded corners on capture (while keeping square windows, sub-elements, and custom drag selections cleanly square) by extracting an exterior-only ScreenCaptureKit window alpha silhouette (`WindowCornerMaskExtractor`) and masking the frozen WYSIWYG display snapshot. Includes per-corner alignment, Z-order corner-occlusion checks so foreground overlapping windows are never clipped, lazy per-window silhouette prefetching with a 120ms commit timeout fallback, and live adaptive rounded selection previews in `SnipOverlayView`.

### Improved
- **Transparent-Corner Preservation in Mosaic & Annotation Baking (`CCXAnnotate`)**: Updated `MosaicImageCache` (CoreImage GPU blur, CPU blur fallback, and pixelate) to mask blurred/pixelated surfaces strictly back to the base image's alpha channel without frosted-veil corner bleed, and updated `AnnotationRenderer.bake` to preserve transparent exterior corners and anti-aliased edge curves across repeated re-bakes while keeping opaque images on the fast single-context path.
- **Borderless Rounded-Corner Floating Pin Rendering & Shadows (`CCXPin`)**: Added transparent-corner detection and corner-radius estimation across all 90° rotations and horizontal/vertical flips (`PinLayout`), suppressed the resting 1pt square border on transparent-corner image pins so WindowServer casts clean rounded shadows, aligned click-through and annotation outlines to zoom-scaled continuous corner radii, and refreshed pin shadows across transforms and toolbar toggles.

## [0.8.3] - 2026-11-25

### Fixed
- **Menu Bar Popover Liquid Glass Corner & Shadow Clipping (`App`)**: Removed `.fullSizeContentView` from the borderless `MenuBarPanel`, clipped `NSHostingView`'s backing layer to a continuous `16pt` corner radius (`masksToBounds = true`), unified `ccxPopoverSurface` on `RoundedRectangle(cornerRadius:style: .continuous)` with `.clipShape`, and removed the redundant macOS 26+ border stroke so Liquid Glass backdrop layers no longer leak alpha into square window corners or produce rectangular WindowServer shadow edges.
- **Floating HUD `NSGlassEffectView` Continuous Corner Clipping (`CCXAnnotate`, `CCXCapture`, `CCXRecord`)**: Hardened floating Liquid Glass HUD surfaces across `AnnotationActionToolbar` (`12pt` primary / `10pt` style), `ScrollCaptureHUDPanel` (`14pt`), and `RecordingControlPanel` (`14pt`) by explicitly clipping each `NSGlassEffectView` backing layer (`wantsLayer`, continuous `cornerRadius`, `masksToBounds = true`), aligned macOS 15 `NSVisualEffectView` fallbacks on `.continuous` corner curves, and added unit tests verifying rounded-corner clipping across all floating HUD panels.

### Improved
- **Annotation Toolbar Brush & Locale-Independent Text Input Icons (`CCXAnnotate`)**: Replaced the pen nib icon (`pencil.tip`) with a clearer artist brush silhouette (`paintbrush.pointed`), replaced the locale-dependent `textformat` symbol (which rendered Chinese `格式` glyphs under `zh-Hans`) with a custom locale-independent vector template `NSImage` (`T` + I-beam insertion cursor, fallback symbol `t.square`), unified hover/selection pill sizing across all toolbar buttons (`alignmentRectInsets = NSEdgeInsetsZero`), and added unit tests verifying byte-identical `en` and `zh-Hans` icon rendering across `.snip` and `.pin` toolbars.

## [0.8.2] - 2026-11-24

### Security
- **In-App Updater Archive & Path Hardening (`CCXCore`)**: Added ZIP archive pre-inspection before `ditto` extraction (blocking excessive entry counts, oversized uncompressed payloads, path traversal, and unsafe symlinks), scoped atomic-updater staging and cleanup path guards to CCX-owned paths, and enforced a strict exact-host GitHub allowlist with repository release path validation.
- **Symlink & File-Safety Defenses (`App`)**: Hardened PNG save-directory validation (`preferredSaveDirectoryURL`) to strip trailing slashes before `lstat`, updated Quick Save collision detection (`nextUniqueURL`) to treat dangling symlinks as occupied, enforced regular-file source and non-symlink destination `lstat` verification in `moveRecordingAtomically`, and restricted pasteboard recording cleanup (`prunePasteboardRecordings`, `clearPasteboardRecordings`, `cleanupPasteboardRecordings`) to `lstat`-verified user-owned regular files and symlinks before `unlink`.
- **Release Script & Repository Hygiene**: Hardened `scripts/package-release.sh` to reject symlinked `.p8` App Store Connect API keys, warn when key file permissions are broader than `600`/`400`, and warn when Apple ID notarization passes `--password` on the command line; added explicit private-key, certificate, and `.env.*` ignore rules in `.gitignore`; and added `SECURITY.md` documenting supported versions, security architecture, and private vulnerability disclosure.

## [0.8.1] - 2026-11-24

### Improved
- **Vibrant Visual Palette Polish (`App`)**: Refreshed the Menu Bar Popover, Settings, and Setup Guide with luminous Apple-calibrated gradient icon badges (`CCXIconBadge` / `CCXBadgePalette`), soft top surface tint washes, and crisp tinted hover/accent surfaces while preserving exact window dimensions and single-line English & Simplified Chinese layouts.
- **Menu Bar Popover Contrast & Accents**: Upgraded the **Snip** / **Pin** / **Record** hero tiles (including vibrant circular tinted hover accessories for **Record**'s folder shortcut and **Pin**'s clipboard clear action, plus vivid orange conflict badges), brightened the **Recent Snips** header row with a crisp blue count capsule and tinted red **Clear** pill, lifted **Floating Pins** control accents, and refreshed the bottom **Ready / Guide · Settings · Quit** utility dock with filled tinted icons and crisper labels.
- **Settings & Setup Guide Cohesion**: Upgraded all Settings row icons, Setup Guide bento cards, permission rows, and shortcut rows to the shared gradient icon badges, and added subtle vibrant symbol accents to the **Setup Guide** and **Clear Snip History** buttons in Settings.
- **Pin Annotation Toolbar Summoning & Double-Click Reliability (`CCXPin`)**: Promoted **Show Toolbar** (**显示工具栏**, `E`) to the first item of every image pin's right-click context menu (including restoring from thumbnail mode), eliminated eager `performDrag` double-click swallowing with a 3pt drag threshold and resilient double-click detection, added an unobtrusive hover toolbar button in the bottom-right corner of image pins, and added direct `E` / `Space` / `1`–`8` / `T` shortcuts on focused image pins.

## [0.8.0] - 2026-11-24

### Added
- **Seamless Background Pre-Download & Silent Idle/Quit Auto-Update (`CCXCore`, `App`)**: Upgraded CCX's native in-app updater to automatically pre-download and cryptographically verify eligible GitHub Releases in the background into a new `.readyToInstall` state, then apply them seamlessly after a short idle debounce once no floating Pins, captures, recordings, OCR tasks, save dialogs, or CCX windows are open — or silently on disk without relaunching when you explicitly quit CCX.
- **Zero-Wait Manual Restart & TOCTOU Signature Re-Verification**: Clicking **Restart** (**立即更新**) in **Settings** or the menu bar popover skips re-downloading, re-verifies the staged bundle's Apple Developer ID signature immediately before staging (falling back cleanly to a fresh download if the temporary payload was purged), and restarts immediately; added periodic 24-hour background update checks for long-running sessions.

### Improved
- **Bilingual Ready-to-Install Update UI**: Added single-line English (`en`) and Simplified Chinese (`zh-Hans`) `.readyToInstall` controls and hints across **Settings → Updates** and the menu bar popover banner, backed by automated `NSFont` pixel-width and updater state-machine regression tests.
- **Capture Toolbar Button Order**: Swapped the **Save** and **Copy** buttons across the Smart Snip, Pin Annotation, and Scroll Capture toolbars so **Copy** sits in the more ergonomic trailing primary action slot.

## [0.7.0] - 2026-11-24

### Added
- **Automatic Simplified Chinese & English Localization (`zh-Hans` / `en`)**: Added native bilingual localization across the entire app — Settings, Menu Bar Popover, Setup Guide, floating pins, Smart Snip & Scroll Capture overlays, Screen Recording HUDs, toasts, dialogs, error notices, and macOS permission prompt `InfoPlist.strings` (`en.lproj` & `zh-Hans.lproj`). Language resolves automatically from macOS **System Settings → Language & Region** via `CCXL10n`, falling back to English for unmatched languages.

### Improved
- **Single-Line Prompt & Microcopy Hardening**: Tightened all prompts, hints, conflict messages, error notices, badges, and buttons across both English and Simplified Chinese so every line renders crisply on a single line without wrapping, clipping, or ellipsis truncation inside the compact Settings (`368pt`), Menu Bar Popover (`316pt`), Setup Guide (`464 × 344`), and floating HUD layouts.

## [0.6.0] - 2026-11-24

### Added
- **Customizable Global Snip Shortcut with Conflict Detection**: Click the **Snip Shortcut** keycaps in **Settings** to record any custom global shortcut (`UserDefaults`-persisted with one-click reset to `⌃⌘X` and live sync across **Settings**, the **Menu Bar Popover**, and the **Setup Guide**). Includes comprehensive validation and inline conflict prompts covering shortcut structure, reserved macOS/app shortcuts, active macOS system shortcuts via Carbon `CopySymbolicHotKeys`, internal duplicates, and live `kEventHotKeyExclusive` conflict detection against other running apps while preserving your previous working binding on conflict.

### Improved
- **Two-Card Settings Layout**: Reorganized the **Settings** window into two clean Liquid Glass cards — **Preferences** grouped cleanly by control type (**Updates**, **Launch at Login**, **Recordings**, and **Snip Shortcut**) and **Permissions** (**Screen Recording**, **Accessibility**, and **Microphone**) — so toggles align cleanly and shortcut recording or conflict hints expand smoothly without shifting neighboring controls.

## [0.5.0] - 2026-11-24

### Added
- **Verified Native In-App Updater (`CCXCore`)**: Added a zero-dependency macOS in-app updater backed by GitHub Releases with strict HTTPS host allowlisting across redirects, streaming SHA-256 verification against `SHA256SUMS.txt`, dynamic Apple Developer ID code-signature and Hardened Runtime validation (`SecStaticCodeCheckValidity`), install-location eligibility checks, pre-quit sibling staging, and rollback-safe atomic app replacement and relaunch.
- **Settings & Menu Bar Popover Update UI**: Added an **Updates** row in **Settings** (automatic daily check toggle, manual **Check** / **Update** / **Cancel** / **Retry** controls, download progress bar, release notes & GitHub fallback links) and a compact, dismissible update banner in the menu bar popover (with a subtle badge dot on **Settings** when dismissed) that safely defers installation while a screen recording or save dialog is active.

### Changed
- Updated privacy copy in Settings, Setup Guide, and README to accurately note that captures and OCR remain completely local with zero telemetry while optional update checks connect only to GitHub Releases.

## [0.4.4] - 2026-11-24

### Added
- **Dedicated Recordings Folder**: Screen recordings (`MP4`, `MOV`, and `GIF`) now save by default to `~/Movies/CCX`, kept cleanly independent from the PNG screenshot save directory and customizable anytime in **Settings → Recordings** (`Choose…` / `Open`).
- **Quick-Open from Menu Bar Popover**: Added a hover-revealed folder accessory button and right-click context menu item (`Open Recordings Folder`) directly on the **Record** tile in the menu bar popover to jump straight to your recordings in Finder.

## [0.4.3] - 2026-11-24

### Fixed
- **Recent Snips Thumbnail Hit-Testing**: Bounded each recent snip thumbnail inside a fixed `60.5 × 38` hit-test and accessibility container (with `.contentShape` and `.allowsHitTesting(false)` on the `.fill`-scaled image overlay) so ultra-wide or tall snips can no longer overflow their hit-test bounds and swallow hover or click events on neighboring thumbnails.

## [0.4.2] - 2026-11-24

### Improved
- **Scrollable Recent Snips Strip**: Synced the full bounded recent snip history (up to 20 snips) into the menu bar popover instead of truncating at 4 entries, keeping `RECENT SNIPS` consistent with the Pin tile's ready count and adding a compact count pill badge beside the section header.
- **Fluid Horizontal Navigation**: Kept the centered static row for `≤ 4` snips and upgraded `> 4` snips to a smooth horizontal `ScrollView` with a natural 5th-thumbnail right-edge peek, dynamic horizontal edge-fade masking, hover-revealed translucent circular quick-step buttons for both trackpad and mouse users, and automatic scroll-to-leading reset when a new snip arrives.

## [0.4.1] - 2026-11-24

### Fixed
- **Settings Window Bottom Clipping**: Disabled AppKit titlebar safe-area injection (`safeAreaRegions = []`) on `NSHostingController` so the window's intrinsic height matches the rendered SwiftUI layout without clipping the bottom footer, added explicit top/bottom padding (`28pt` top, `16pt` bottom), widened the window (`344pt` → `368pt`) to prevent row truncation in worst-case states, and ensured dynamic banners resize the window cleanly.
- **Setup Guide (Onboarding) Layout & Spacing**: Disabled titlebar safe-area deduction in `OnboardingWindowController`, expanded the window from `440 × 300` to `464 × 344`, and increased per-step top/bottom padding (`28pt` top, `12pt` bottom) so all three steps have generous breathing room with zero cramping or text truncation.
- **Menu Bar Popover Sizing**: Disabled safe-area injection defensively on `NSHostingView` and widened the popover (`304pt` → `316pt`, recent snip thumbnails `57.5pt` → `60.5pt`) so Quick Action tile badges always have ample horizontal breathing room.
- **Multi-Display Window Placement**: Fixed opening the Setup Guide from Settings or the menu bar popover drifting onto a different external display by centering the Setup Guide over Settings when opened from Settings, resolving displays by center-point and largest intersection area (with active-cursor fallback), validating the menu bar popover's display anchor, and repositioning open Settings/Guide windows when triggered from another monitor.
- **Capturable Menu Bar Popover**: Restored the ability to capture CCX's own menu bar popover via the global `⌃⌘X` shortcut by removing `sharingType = .none` from `MenuBarPanel` and keeping the popover open until the snip overlay takes focus (while still auto-hiding when launching Snip or Record from inside the popover).

## [0.4.0] - 2026-11-24

### Added
- **Screen Recording (`CCXRecord`)**: Hardware-accelerated region and full-display recording via ScreenCaptureKit and VideoToolbox supporting `MP4` (H.264), `MOV` (HEVC), and memory-bounded `GIF`, with optional system audio and microphone dual-audio mixing, true pause/resume, adjustable capture border, live menu bar timer, and atomic Copy / Save / Quick Save / Reveal in Finder actions.
- **Persistent Recent Snips & Deduplication**: Private user-only disk cache (`0700`/`0600`) for recent snips with visual fingerprinting to prevent duplicate floating pins.
- **Inline Pin Annotation**: Re-editable annotation canvas directly inside floating image pins (shapes, arrows, freehand pen, highlighter, inline text, step counters, mosaic/blur, undo/redo).
- **Public Release Packaging**: Universal Binary (`arm64` + `x86_64`) `Release` build configuration with Hardened Runtime, microphone entitlement (`com.apple.security.device.audio-input`), secure timestamping, and reusable `scripts/package-release.sh` verification & DMG/ZIP/SHA-256 packaging pipeline.
- **Reopen & First-Run Polish**: Re-opening `CCX.app` while already running now opens the Setup Guide (if permissions are needed), the menu bar popover, or Settings (when the status icon is occluded); added Setup Guide & Clear Snip History controls, hotkey conflict detection/retry, and Screen Recording live verification in Settings.

### Improved
- **Usability & Ergonomics**:
  - Fixed revoked Screen Recording TCC detection via tri-state live verification override.
  - Scoped all global/local keyboard monitors across recording and scroll capture so typing `Esc` or shortcuts in other apps or CCX windows never aborts an active session.
  - Fixed `Esc` precedence in floating pins (cancels inline text → cancels annotation session → closes pin), `⌘D` annotation duplication, slider undo coalescing, and non-destructive atomic file replacement on save.
  - Excluded `ToastHUD` and `MenuBarPanel` from captures/recordings (`sharingType = .none`), added quit confirmation while recording, and fixed popover context-menu dismissal and vertical clamping.
- **Performance & Memory**:
  - Upgraded `PixelMagnifierView` and floating image pins to GPU `CALayer` compositing; eliminated whole-framebuffer copies in `CCXColorSample.samplePixel` and O(N) allocations in `parseHex`.
  - Added explicit memory budgets and backpressure queues across `ClipboardStore`, `MosaicImageCache`, `ScrollImageStitcher`, `ScrollCaptureEngine`, `VideoRecordingWriter`, and `GifRecordingEncoder`.
  - Paused periodic TCC polling once permissions are granted and eliminated redundant 1Hz popover layout passes during recording.
- **Security & Robustness**:
  - Enforced `lstat`/`O_NOFOLLOW` non-symlink, user-owned `0700`/`0600` file security across snip history, recording staging, and pasteboard temp directories.
  - Added decompression-bomb pixel/byte caps, FIFO/non-regular file rejection, corrupt JSON/PNG self-healing, non-finite/overflow geometry guards, HDR color-space fallbacks, and Swift 6 strict-concurrency teardown safety across all 5 packages.

## [0.3.3] - 2026-11-22
- Improved region detection, direct annotation box editing, mosaic clarity, and continuous stroke sizing.

## [0.3.2] - 2026-11-22
- Fixed scrolling capture dimension sync, sidebar detection, and small-scroll stitching accuracy; toggled popover consistently on menu bar left and right click.

## [0.3.1] - 2026-11-22
- Added fixed-sidebar detection and window corner masking during scrolling capture stitching.

## [0.3.0] - 2026-11-22
- Added native ScreenCaptureKit scrolling screenshot capture with sticky-bar stitching, live preview, and auto-scroll.
- Optimized 120Hz magnifier/hover/Accessibility IPC and added square drag, Space-move, and Option-arrow resize.

## [0.2.0] - 2026-11-22
- Added repeat-last-region snip, quick-save PNG, native Vision OCR, pin flip/border/shadow/HUD controls, zero-decode clipboard peek, cached thumbnails, lazy TIFF copy, draggable annotation toolbar, and trackpad-swipeable onboarding.
