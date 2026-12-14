# AGENTS.md

Instructions for agents working in this repository.

## Project

**CCX (Control · Command · X)** is a native Swift 6 macOS menu bar utility focused strictly on three core workflows, plus a verified in-app updater and automatic `en`/`zh-Hans` localization:

- **Capture**: Smart Snip (`⌃⌘X` + optional Delayed Snip, Quick OCR, Pin from Clipboard, Start/Stop Recording, Toggle All Pins, and Unlock Click-Through global hotkeys in Settings with conflict detection; Delayed Snip `3s`/`5s`/`10s` with non-activating Liquid Glass countdown HUD via toolbar `⏱`/`D` preserving region, menu bar quick bar, or optional global hotkey, synced across entry points; symmetric Record `.ready` ↔ Smart Snip quick switching preserving the exact selected region; per-PID adaptive AX slow-query pacing with `[weak view]` completion safety), Scroll Capture (`L`) with live preview, non-key HUD presentation (`orderFrontRegardless()`, global unmodified `Esc` cancellation, auto-focus on bottom/limit), pre-copy unchanged-frame rejection, bounded `ScrollBGRABufferPool` (max 3), sticky header/sidebar detection, automatic right-edge dynamic scrollbar thumb removal (`ScrollScrollbarCleaner`), and memory-bounded progressive-release stitching, non-destructive annotations (rectangle, ellipse, arrow, freehand pen with O(1) cached `cachedPolylineBounds`, highlighter, inline text, auto-incrementing step counters, active-ROI live GPU blur/mosaic with `MosaicImageCache.clearSharedGPUCaches()`, `AnnotationItem.clearTextMeasureCache()`, and `SnipCoordinator.purgeCachedResources()`, undo/redo, cached zoom-scaled brush cursors, dark smoked `.clear` Liquid Glass HUDs without stray focus rings, unified `[OCR] [Save] [Pin] [Copy] [×]` finish order, right-click-safe toolbar, modal `?` Liquid Glass cheat sheet blocking click-through, shared `AnnotationInteractionEngine`), 120Hz GPU pixel magnifier & color picker (`HEX` / `RGB` / `HSL`, Retina HiDPI / Display P3, persisted across displays/sessions), and fast on-device Apple Vision OCR (`T`) using Vision Rev 3's unified CJK+Latin model (`automaticallyDetectsLanguage = false`, `["zh-Hans", "zh-Hant", "en-US"]`), single-pass batched text + QR/2D barcode detection (skipping eager barcode scans on ultra-tall scroll captures `>3200px` or aspect ratio `>3:1`, with text-only fallback), spatial layout reconstruction (`2.5×` column tab spacing), context-aware full-width→ASCII punctuation normalization for code/logs/URLs/non-CJK brackets while preserving CJK prose punctuation, and persistent spinning `ToastHUD.showProgress` + CJK-weighted completion toasts.
- **Pin**: Always-on-top floating `NSPanel` windows across Spaces and full-screen apps with GPU-accelerated zoom (including zero-idle-cost `PinMagnifyGestureRouter` two-tier background trackpad pinch routing with optional Accessibility `CGEventTap` swallowing + AppKit global/local `.magnify` monitors, phase/anchor locking, scroll suppression, and `PinTextScrollView` forwarding for pinch & `⌥`/`⌃` opacity scroll), lazy Liquid Glass auxiliary subviews (`PinHoverCircleButton` top-left hover `×` close across all pin kinds + bottom-right annotate on image pins, `PinClickThroughBadgeView`, `PinHUDView`), pixel-bounded Retina backing stores for direct-drawn `.text`/`.color` pins, 90° rotation, horizontal/vertical flip, opacity control (`⌥+Scroll`), click-through mode (with low-opacity legible outline & badge), thumbnail collapse, inline re-editable annotation toolbar (dark smoked `.darkAqua` `PinToolbarPanel` with shadow, `✓ | ×` divider separating Done Editing from Close Pin `⌘W`, scroll-wheel thickness + non-key click focus recovery, entered/toggled via bottom-right hover button, double-click, right-click menu, `E`, `Space`, or `1`–`8`, with progressive `Esc`, auto-commit on `⌘W`, PNG-compacted idle `baseImage` + trimmed undo stack, and non-key cursor/mosaic pause), read-only selectable text copy mode on text pins (`E`/`T`/menu), mode-aware context menus (`PinPanel+ContextMenu`) & contextual modal `?` cheat sheets (`sharingType = .none`), LIFO reopen of recently-closed pins (`⇧⌘T` in popover/pins, 5-item memory-bounded FIFO eviction buffer), display-disconnect rescue, on-device OCR, lazy-loaded `RecentSnips` history (`0700`/`0600` user-only cache) with configurable retention policy (`keep20`, `clearAfter24Hours` with one-shot expiry and wake/clock rechecks for history and `$TMPDIR/CCXPasteboard`, pure in-memory zero-disk `clearOnQuit`, `disabled`), current-host-only clipboard writes with default-on `org.nspasteboard.TransientType` + `org.nspasteboard.ConcealedType` Private Clipboard tagging, and automatic skipping of third-party concealed/transient clipboard items.
- **Record**: Hardware-accelerated region and full-display screen recording (`MP4` H.264 / `MOV` HEVC via VideoToolbox, zero-dependency streaming `GIF89a` over an unlinked `F_NOCACHE` `0600` spool file with fail-fast `onError` on `ENOSPC`) with dark smoked Liquid Glass HUDs without stray focus rings (resigning key focus during `.recording`/`.paused`/`.finalizing` so typing and shortcuts remain in the recorded app, double-click HUD position reset, size-label collision avoidance, `cursorarrow.slash` inactive toggle, resting red `×`, live `Shift` 1:1 / `Move` border badges), symmetric `.ready` ↔ Smart Snip switching (`S`, toolbar Snip button, or global Snip hotkey) preserving the exact selected region, optional 3-second countdown (`Return`/`Space` or **Start Now** button skip), vDSP-accelerated audio mixing with dedicated audio queue and live microphone RMS meter (`Accelerate`/`vDSP_rmsqv`), true pause/resume timeline offsetting (disabling `captureMicrophone` during pause), mid-recording display-disconnect salvage, a dedicated recordings folder (`~/Movies/CCX`, configurable independently from PNG save paths), non-destructive Save As cancel recovery (hiding the recording border during Save As), and pause-before-prompt + `.finalizing` discard confirmations.
- **Verified In-App Updater, Release Notes & Localization**: Zero-dependency updater checking GitHub Releases metadata over HTTPS (**offline by default** via Settings 4-mode picker (`offline`, `manual`, `autoCheck`, `autoInstall`), with `cleanupUninstalledStagingOnTerminate()` and recursive `$TMPDIR/CCXUpdates` resource accounting), optional fail-closed offline Ed25519 manifest verification (`SHA256SUMS.txt.sig` pinned via `Info.plist` `CCXManifestSigningPublicKey` / `$(CCX_MANIFEST_SIGNING_PUBLIC_KEY)`), streaming SHA-256 verification against `SHA256SUMS.txt`, pre-extraction ZIP validation (extra-field allowlist, disjoint spans/zero slack, APFS NFC/NFD normalization, 64 KB streaming DEFLATE bomb guard via `Compression`), Apple `Security` framework code-signature validation (Developer ID, matching Bundle ID/Team ID, Hardened Runtime, strict entitlements allowlist, trusted secure timestamp, revocation checking with offline tolerance, Apple Notarization), and post-exit ownership + strengthened `codesign -R` verification (`CFBundleShortVersionString` + forbidden debug/escape entitlement exclusions) before idle auto-install or quit-time replacement; offline bilingual **Release Notes** viewer (`ReleaseNotes.json` + `ReleaseNotesWindowController`); automatic + live-switchable `en`/`zh-Hans` localization (`CCXLanguagePreference`, English default/fallback).

## Target Environment & Toolchain

- **Primary Local Host**: Apple Silicon (M1 Max, Metal 4, 14" Liquid Retina XDR display with Notch) running **macOS 27.3**.
- **Toolchain**: Full **Xcode 27.2**, **Swift 6.4.2**, **`MacOSX27.2.sdk`**, **XcodeGen 2.48.0**, `swiftlint`, `swiftformat`.
- **Deployment Target**: **`macOS 15.0` (Sequoia)** baseline (Universal Binary `arm64` + `x86_64`), compiled against `MacOSX27.2.sdk` with progressive `#available(macOS 26.0, *)` enhancements (HDR `SCScreenshotConfiguration`, Liquid Glass `NSGlassEffectView` / `.glassEffect()`).
- **Stack**: Pure native Swift 6 (`AppKit` + `SwiftUI` + `ScreenCaptureKit` + `Metal` / `CoreImage` + `AVFoundation` / `VideoToolbox` + `Vision` + `Compression` + `CryptoKit` + `Security`) with zero third-party runtime dependencies, organized as an XcodeGen (`project.yml`) `.app` + `CCXTests` host test target backed by local modular SwiftPM packages.

## Build, Signing, and Launch

### Sandboxed Shell Rule (`DEVELOPER_DIR`)

In sandboxed shells, `swift`, `xcodebuild`, and `xcrun` fail with `EPERM` reading `/var/db/xcode_select_link` unless `DEVELOPER_DIR` is set explicitly. Always prefix CLI toolchain commands in sandboxed shells:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
```

### Local `.app` Build, Code Signing & Launch (Host / Unsandboxed)

Full `.app` generation, `MetalToolchain` shader compilation (`~/Library/Developer/DVTDownloads`), Keychain signing, and LaunchServices launch require host (unsandboxed) execution:

1. **Resolve the exact `DEVELOPMENT_TEAM` (`OU`) from the installed certificate** (do **not** assume the parenthesized per-certificate identifier in `Apple Development: <Name> (<CERT_ID>)` is the Team ID):

   ```bash
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```

2. **Configure signing explicitly in `project.yml`** (XcodeGen defaults to Automatic signing, where passing only `CODE_SIGN_IDENTITY` fails with `"Signing for CCX requires a development team"`). Manual signing requires no provisioning profile on macOS since CCX is non-sandboxed and uses no restricted entitlements:

   ```yaml
   settings:
     base:
       MACOSX_DEPLOYMENT_TARGET: "15.0"
       CODE_SIGN_STYLE: Manual
       DEVELOPMENT_TEAM: "<OU from openssl subject>"
       CODE_SIGN_IDENTITY: "Apple Development"
       PROVISIONING_PROFILE_SPECIFIER: ""
   ```

   *(Alternative: `CODE_SIGN_STYLE: Automatic` with `DEVELOPMENT_TEAM` set and without overriding `CODE_SIGN_IDENTITY`. Never commit a personal `DEVELOPMENT_TEAM` into `project.yml`; pass it via `DEVELOPMENT_TEAM`, untracked `Config/LocalSigning.xcconfig`, or `scripts/build-and-run.sh` auto-detection. For external release distribution, sign with a `Developer ID Application` certificate + Hardened Runtime + `com.apple.security.device.audio-input`.)*

3. **Generate, build, install to `/Applications/CCX.app`, and launch via LaunchServices** (launch as a real `.app` bundle in `/Applications` so macOS tracks TCC grants by `CFBundleIdentifier` and displays CCX in System Settings):

   ```bash
   ./scripts/build-and-run.sh
   # Optional flags: --build-only (compile without replacing/launching), --no-install (run from .build/xcode), --no-bump, --release
   ```

   Under the hood, `scripts/build-and-run.sh` runs `xcodegen generate`, builds with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`, replaces `/Applications/CCX.app` atomically, registers it with LaunchServices, and launches `/Applications/CCX.app`.

4. **TCC & Bundle Requirements**:
   - **Non-App-Sandbox** (`com.apple.security.app-sandbox` omitted or `false`) — required for cross-app `AXUIElement` inspection and optional `CGEventTap`.
   - Fixed `CFBundleIdentifier` (`com.lizhichaox.ccx`), `LSUIElement = true`, `NSApp.setActivationPolicy(.accessory)` (required for floating `NSPanel`s above other apps' full-screen Spaces), and `NSHighResolutionCapable = true`.
   - Include `NSScreenCaptureUsageDescription`, `NSAudioCaptureUsageDescription`, and `NSMicrophoneUsageDescription` in `Info.plist`.
   - Signing with a valid `Developer ID Application` certificate (preferred automatically by `scripts/build-and-run.sh` to match notarized releases and in-app updates) or `Apple Development` identity keeps a stable Designated Requirement so **Screen Recording** and **Accessibility** TCC grants persist across rebuilds (never use ad-hoc `-` signing for local TCC testing).
   - After the initial Screen & System Audio Recording grant, **quit and relaunch `CCX.app`** (macOS loads Screen Recording TCC only at process start). Reset during onboarding tests with `tccutil reset ScreenCapture com.lizhichaox.ccx`.
   - Keep a runtime `MTLDevice.makeLibrary(source:)` fallback so shader tests run in headless/sandboxed environments without `MetalToolchain` access.

### Versioning & Build Management

- `project.yml` is the single source of truth for `MARKETING_VERSION` (`MAJOR.MINOR.PATCH`) and `CURRENT_PROJECT_VERSION` (integer build number), injected into `App/Info.plist` via `$(MARKETING_VERSION)` and `$(CURRENT_PROJECT_VERSION)`.
- Bump `MARKETING_VERSION` according to change size using `./scripts/bump-version.sh <patch|minor|major|X.Y.Z>`:
  - Use **`./scripts/bump-version.sh patch`** (`0.13.x`) for small fixes, UI polish, performance tweaks, and security hardening.
  - Reserve **`minor`** for new user-facing features or capability expansions, and **`major`** for major milestones or breaking changes.
- `./scripts/build-and-run.sh` automatically increments `CURRENT_PROJECT_VERSION` by `+1` on every build (pass `--no-bump` only for dry rebuilds that should not advance the build number).

## Architecture

```text
project.yml            XcodeGen project manifest (version, build number, CCX + CCXTests targets, build settings)
SECURITY.md            Security policy, local-first privacy architecture, and vulnerability reporting
Config/                Shared build settings (CCX.xcconfig, LocalSigning.xcconfig.example)
Design/Icon/           Generated SVG icon masters (icon-light.svg, icon-dark.svg)
App/                   CCXApp target (Info.plist, CCX.entitlements, Assets.xcassets, Resources/ (ReleaseNotes.json, en.lproj, zh-Hans.lproj),
                       CCXApp, AppDelegate, AppDelegate+MenuBar, AppFileSaveCoordinator, AppHotKeyCoordinator,
                       DelayedSnip/ (DelayedSnipController), MenuBarController, MenuBar/ (MenuBarController+Events,
                       MenuBarPanelModel, MenuBarPopoverView, MenuBarHeroAndRecentViews, MenuBarPinsAndFooterViews),
                       Settings/ (SettingsModels, SettingsWindowController, SettingsPreferencesCard,
                       SettingsChromeComponents, SettingsShortcutsSection, SettingsPrivacyAndResourceSections,
                       ReleaseNotesView, ReleaseNotesWindowController), Onboarding/ (OnboardingWindowController,
                       OnboardingStepViews), Components/SharedBrandComponents, Utilities/ (AppRelauncher, AppUtilities),
                       PermissionStatusModel, DismissibleWindow, ToastHUD)
AppTests/              CCXTests host unit-test target (AppTerminationAndArbiterTests, AppRecordingSaveQueueTests,
                       AppLocalizationLayoutTests, AppDelayedSnipTests, AppReleaseNotesTests; wired into CCX scheme with gatherCoverageData: true)
Packages/
  CCXCore/             Shared primitives: PrivateFileSecurity (fd-anchored POSIX security), LiquidGlassSurface
                       (AppKit/SwiftUI dark smoked .clear glass chrome), ConcurrencyUtils (TeardownBag, UncheckedSendableBox,
                       withTimeoutRace), CoordinateConverter (Quartz <-> AppKit, HiDPI/Notch/multi-display),
                       ColorSample, DelayedSnip, ReleaseNotes, HotKeys (Carbon multi-action + conflict detection),
                       Localization (CCXL10n + live CCXLanguagePreference), PermissionManager, Clipboard/ (ClipboardModels,
                       ClipboardPasteboard, ClipboardImageCodec, ClipboardStore: retention policies, .clearOnQuit in-memory mode,
                       TransientType + ConcealedType, LocalTextEditing), LocalFileAccess,
                       SnipHistoryPersistence + SnipHistoryPreviews (0700/0600, lazy thumbnail startup),
                       ResourceUsage, ImageFingerprint, TextRecognizer (Vision Rev 3 unified CJK+Latin OCR, single-pass
                       batched QR/2D barcode detection, context-aware punctuation normalization, 2.5× column spacing),
                       ActivityArbiter, AtomicFileWriter, Updater/ (UpdateModels, UpdateURLPolicy, UpdateReleaseParser,
                       UpdateChecksumVerifier + AppUpdateManifestVerifier, UpdateCodeSignatureVerifier, UpdateArchiveValidator,
                       UpdateInstaller, UpdateSessionDelegate, AppUpdateManager, AppUpdateManager+Pipeline)
  CCXAnnotate/         AnnotationDocument, AnnotationInteractionEngine (shared Snip/Pin interactive state machine),
                       AnnotationRenderer, BrushCursorCache, ShortcutCheatSheetView (modal '?' Liquid Glass panel),
                       Models/ (AnnotationModels, AnnotationGeometry), Mosaic/ (MosaicImageCache, MosaicFilterKernels),
                       Toolbar/ (AnnotationActionToolbar, AnnotationToolbarControls)
  CCXCapture/          ScreenSnapshotEngine (ScreenCaptureKit 15.0 + 26.0 HDR), Detection/ (SmartElementDetector,
                       WindowListScanner, OverlayCardClusterer, AXElementReader, AXOverlayCardExtractor, AXQueryWorker),
                       Overlay/ (SnipOverlayController + Export, SnipOverlayView + Annotation/Chrome/Hover/Keyboard),
                       Scroll/ (ScrollCaptureEngine, ScrollCaptureController, ScrollCapturePanels, ScrollCaptureControls,
                       ScrollFrameBuffer, ScrollRegionAnalyzer, ScrollAlignmentSolver, ScrollImageStitcher,
                       ScrollScrollbarCleaner),
                       WindowCornerMaskExtractor (+Patches), SelectionStateMachine, SnipCoordinator,
                       AnnotationCanvasView, PixelMagnifierView, CaptureModels
  CCXPin/              Panel/ (PinPanel + Shortcuts/ContextMenu, PinContentView + Interaction, PinAuxiliaryViews,
                       PinSelectableTextView), Annotation/ (PinAnnotationController + InlineText/Input),
                       PinMagnifyGestureRouter (zero-idle-cost background pinch routing),
                       PinManager (screen rescue + LIFO reopen with 5-item FIFO eviction), PinModel, PinLayout,
                       PinCornerAnalyzer
  CCXRecord/           ScreenRecordingEngine (SCStream), VideoRecordingWriter (+Audio: AVAssetWriter/VideoToolbox +
                       dedicated audioQueue), GifRecordingEncoder (+Spool) + StreamingGifWriter (+LZW: pure-Swift
                       streaming GIF89a over unlinked F_NOCACHE 0600 spool), AudioSampleMixer + AudioSampleNormalizer
                       (vDSP-accelerated mix + RMS meter), RecordingTimeline, RecordingFrameAdjuster, RecordingModels,
                       RecordingFileSecurity, HUD/ (RecordingBorderPanel (+Interaction), RecordingControlPanel (+Layout),
                       RecordingHUDControls, MicLevelMeterView), Coordinator/ (RecordingCoordinator + Capture/Input)
scripts/
  build-and-run.sh     Generates CCX.xcodeproj, signs, builds, installs /Applications/CCX.app, launches (global EXIT trap)
  bump-version.sh      Updates MARKETING_VERSION (patch|minor|major|canonical X.Y.Z) in project.yml (0644)
  package-release.sh   Builds signed Universal Binary with Hardened Runtime, verifies bundle/spctl/post-staple codesign
                       and Info.plist Ed25519 pubkey match, emits DMG/ZIP + SHA256SUMS.txt + optional SHA256SUMS.txt.sig
  check-secrets.sh     Audits tracked files (--all), staged changes (--staged), or pushed commits (--push) for secrets/local config
  verify-all.sh        One-command local check: secrets audit, shell lint, git diff --check, 5-package tests, optional --build (Release + CCXTests)
  generate-icons.py    Generates Design/Icon SVGs and app icon assets into App/Assets.xcassets
.githooks/
  pre-commit           Runs scripts/check-secrets.sh --staged
  pre-push             Runs scripts/check-secrets.sh --push
```

## Engineering & Verification Guardrails

- **ScreenCaptureKit only for pixel capture**: Never call `CGWindowListCreateImage*` or `CGDisplayCreateImage` (marked `SCREEN_CAPTURE_OBSOLETE(..., 15.0)` in `MacOSX27.2.sdk`). `CGWindowListCopyWindowInfo` remains valid for Z-order window metadata and `CGWindowID` -> `SCWindow` matching.
- **No iOS-only ScreenCaptureKit APIs**: Do not reference `SCVideoEffectOutput` (unavailable on macOS).
- **Zero-copy GPU pipelines & hardware recording**: Route `SCStream` `IOSurface`-backed `CVPixelBuffer` frames directly into `AVAssetWriter` (VideoToolbox) with `RecordingTimeline` PTS offset shifting for true pause/resume and a dedicated `audioQueue` for vDSP audio mixing, avoiding CPU frame readbacks on hot paths. Keep GIF export memory-bounded via pure-Swift streaming `GIF89a` (`StreamingGifWriter` + `GifRecordingEncoder` over an unlinked `F_NOCACHE` `0600` spool) with zero third-party runtime dependencies.
- **Shared Core Primitives & Swift 6 Strict Concurrency**:
  - Use `PrivateFileSecurity` for all private directory/file creation, symlink checks, permission tightening, reading, removal, and atomic writes (never introduce ad-hoc path-based `lstat` + `chmod` / `unlink` sequences).
  - Use `CCXLiquidGlassSurface` / `.ccxGlassSurface(...)` for AppKit and SwiftUI glass surfaces and hairline dividers instead of duplicating `#available(macOS 26.0, *)` `NSGlassEffectView` / `NSVisualEffectView` boilerplate.
  - Use `TeardownBag` (`OSAllocatedUnfairLock`-backed) for synchronous `deinit` cleanup on `@MainActor` classes and `UncheckedSendableBox` when bridging non-Sendable system objects across verified isolation boundaries — keep `nonisolated(unsafe)` at zero across `App/` and `Packages/*/Sources/` and keep individual source files under 800 LOC.
- **Non-blocking UI element detection**: Always run `AXUIElementCopyElementAtPosition` on a throttled/debounced background queue with timeout fallback to window bounds so 120Hz overlay tracking never stalls on Chromium/Electron apps.
- **Global hotkeys without TCC friction**: Use Carbon `RegisterEventHotKey` for core shortcuts; keep `CGEventTap` optional and gated on Accessibility trust.
- **UI & Localization Guardrails**:
  - Support automatic `en` and `zh-Hans` localization via `CCXL10n` (following macOS System Settings → Language & Region, with English as the default and fallback for all other languages).
  - Enforce **no wrapped, truncated, or folded prompts** across Settings (`368pt`), Menu Bar Popover (`316pt`), Setup Guide (`464 × 344`), and floating HUDs in both `en` and `zh-Hans` (verified by `NSFont` pixel-width unit tests).
  - Keep floating HUDs (`RecordingControlPanel`, `ScrollCapturePanels`, `AnnotationActionToolbar`, `ToastHUD`) cohesive with dark smoked Liquid Glass surfaces (`.darkAqua`, dark `tintColor`, `0.75pt` white rim) and suppressed stray AppKit focus rings (`focusRingType = .none`, `refusesFirstResponder = true`, `initialFirstResponder = nil`).
  - Configure modal `NSAlert` windows with `[.canJoinAllSpaces, .fullScreenAuxiliary]` (never combine `.canJoinAllSpaces` with `.moveToActiveSpace`, which throws `NSInternalInconsistencyException`) and restore the previous external frontmost app after dismissal when applicable.
- **Security & Secret Hygiene Guardrails**:
  - Enable local hooks once per clone via `git config core.hooksPath .githooks` so `pre-commit` and `pre-push` automatically run `scripts/check-secrets.sh`.
  - Never commit `.env`, `Config/LocalSigning.xcconfig`, signing keys/certificates, hardcoded credentials, or local macOS home paths; audit anytime with `./scripts/check-secrets.sh --all`.
  - Run `./scripts/verify-all.sh` (or `./scripts/verify-all.sh --build` for full Release compilation + `CCXTests` host unit tests) before handing off changes.
- **Language & repository discipline**:
  - Keep all code comments, repository documentation, and commit messages in English (localized UI strings belong only in localization resources).
  - Do not add GitHub Actions workflows unless explicitly requested; run tests, linting, and builds locally.
  - Make clean, atomic commits (one logical change per commit) and never modify sibling repositories.
  - Before handing off changes, run `./scripts/verify-all.sh` (or `git diff --check` and applicable `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test` / build checks), and report any sandbox vs. code failures explicitly.
