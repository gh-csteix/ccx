# Working on CCX

CCX is a resident macOS menu bar app for **Capture, Pin and Record**.
Keep user content on this Mac, minimize idle work and keep interactions responsive.
Use native Apple frameworks and local Swift packages with no third-party runtime dependencies.

Read [README.md](README.md) for features and shortcuts, [SECURITY.md](SECURITY.md) for trust boundaries
and [project.yml](project.yml) for build settings.

## Protect user data

- Process pixels, audio, OCR, annotations and clipboard content locally. Never upload user data or add analytics,
  telemetry, crash reporting or cloud processing. Log fixed diagnostic messages only. Omit paths, text,
  coordinates, window IDs, frame details, timestamps and raw system errors.
- Default to `offline` for missing, unknown and legacy update preferences. Block checks, downloads and installs
  while offline. Switching to offline cancels update tasks and clears prepared updates. Allow GitHub requests only
  after opt-in. `manual` requires a click. Only `autoCheck` and `autoInstall` schedule checks. Only `autoInstall`
  permits unattended installation.
- Route clipboard writes, including annotation and pin text, through `ClipboardStore` with `.currentHostOnly`.
  Keep Private Clipboard on by default. Its `org.nspasteboard.TransientType` and `org.nspasteboard.ConcealedType`
  markers are advisory. Skip marked external items. Inspect only advertised types when refreshing the menu.
  Read external payloads on explicit pin actions. Check the revision before asynchronous writes.
  History cleanup and quit must preserve other apps' copies. Only an explicit Clear clipboard may clear those.
- Use `PrivateFileSecurity` for private storage. Preserve descriptor-based access, symlink and hard-link checks,
  `0700` directories and `0600` files. Use `AtomicFileWriter` for exports. Keep replacements owner-only where supported.
  Apply `LocalFileAccess` to reusable destinations and clipboard file imports. Reject network mounts, known cloud
  roots, placeholders and symlinks. Quick Save defaults to Pictures and Movies/CCX. Honor explicit Save As choices
  without reusing an ineligible destination.
- Keep `clearOnQuit` snip history in memory and `disabled` history empty. Both clear persisted history, including
  previews. For disk-backed history, validate previews against originals, expire and evict both together, and
  protect originals across startup races and failed index writes.
- Test with synthetic images and audio, unique pasteboards, isolated defaults, temporary directories and mock
  update transports. Keep personal captures, logs, credentials, signing material and local home paths out of Git.

## Minimize idle work

- Prefer events and cancellable one-shot deadlines. No idle capture streams, display loops, clipboard polling,
  repeated directory scans or keep-awake assertions. Stop permission polling when its last window closes.
  Remove pinch monitors and event taps when no visible pin is interactive. Tear down observers, tasks and timers
  on cancellation, failure and completion.
- Under `clearAfter24Hours` schedule the earliest pending expiry. Recheck on launch, wake and clock changes.
  Handle temporary clipboard recordings even with no snips. Opening the menu must not rescan recording folders.
- Restore history lazily. Bound previews, decoded images, pin undo and reopen buffers, scroll frames and GPU caches.
  Drop unchanged scroll frames before copying and release stitched frames progressively. Purge caches under pressure.
- For performance changes compare equivalent Release workloads. Separate cold setup, warm reuse, active work and
  settled idle. Record duration, CPU as a fraction of one core, memory footprint, wakeups and disk I/O as relevant.
  Report aggregate counters only. CPU samples alone cannot establish battery savings.
  Socket snapshots can miss brief connections.

## Where to work

| Area | Entry point | What to check |
| --- | --- | --- |
| Lifecycle and UI | `App/`, `AppTests/` | Use `ActivityArbiter`. Open pins defer silent installs but allow quit. |
| Shared services | `Packages/CCXCore/` | Clipboard, history, permissions, hotkeys, geometry, Vision OCR and updates. |
| Capture | `Packages/CCXCapture/` | Preserve the exact selection across delayed snips and Snip ↔ Record switches. |
| Annotation | `Packages/CCXAnnotate/` | Share `AnnotationInteractionEngine`. Limit GPU effects to the active region. |
| Pins | `Packages/CCXPin/` | Non-activating panels across Spaces, click-through, gestures and display rescue. |
| Recording | `Packages/CCXRecord/` | Stop the mic on pause. Recover on display loss or Save As cancellation. |

### Implementation constraints

- Target macOS 15 with Swift 6 strict concurrency. Gate macOS 26 enhancements with `#available` and retain fallbacks.
  Keep source files under 800 lines. Use `TeardownBag` for synchronous teardown and `UncheckedSendableBox` only across
  verified isolation boundaries. Keep `nonisolated(unsafe)` out of app and package sources.
- Use ScreenCaptureKit for pixels and `CGWindowListCopyWindowInfo` only for metadata. Never use
  `CGWindowListCreateImage*`, `CGDisplayCreateImage` or iOS-only `SCVideoEffectOutput`. Throttle AX hit tests
  per PID off the main thread with a timeout, window fallback and weak view references.
  Use Carbon `RegisterEventHotKey` for shortcuts. Gate optional `CGEventTap` use on Accessibility trust.
- Pass IOSurface-backed `CVPixelBuffer` frames from `SCStream` to `AVAssetWriter` using VideoToolbox.
  Keep `RecordingTimeline` offsets and a separate audio queue. Stream GIFs through the unlinked `0600`
  `F_NOCACHE` spool and surface disk-full errors. Keep the runtime `MTLDevice.makeLibrary(source:)` fallback.
- Reuse `CCXLiquidGlassSurface` and `.ccxGlassSurface` for dark HUDs. Avoid focus rings and focus theft.
  Use `[.canJoinAllSpaces, .fullScreenAuxiliary]` for alerts. Never combine `.canJoinAllSpaces` with
  `.moveToActiveSpace`. Restore the previous external app when appropriate.
- Localize through `CCXL10n` with live `en` and `zh-Hans` switching and English fallback. Keep new translations
  in localization resources. Check single-line prompts in Settings (368 pt), the popover (316 pt), onboarding
  (464 × 344 pt) and HUDs. Run `AppLocalizationLayoutTests` and `AppReleaseNotesTests` for affected UI copy.

## Keep the guides current

Update affected instructions in the same change as the behavior. Check shortcuts, defaults and bilingual
settings help against the implementation. Keep user steps in [README.md](README.md), data handling and release
safeguards in [SECURITY.md](SECURITY.md), and command options in the corresponding script's `--help`.
For releases, match versions and dates in [CHANGELOG.md](CHANGELOG.md) and the
[bilingual catalog](App/Resources/ReleaseNotes.json). Preserve historical entries.
Run `python3 scripts/check-docs.py` for local links and release alignment. Review meaning and external links separately.

## Verify changes

Run from the repository root. In sandboxed shells set `DEVELOPER_DIR` before Swift, `xcrun` or `xcodebuild`.
Each package has its own manifest. This example runs the local clipboard suite.

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --package-path Packages/CCXCore --filter LocalClipboardTests
```

Choose the row that covers the change. `verify-all.sh` sets `DEVELOPER_DIR` and preserves the build number.

| Change | Before handoff |
| --- | --- |
| Docs only | Run the docs check, `git diff --check`, `git diff --cached --check` and `./scripts/check-secrets.sh --all`. |
| Packages or scripts | `./scripts/verify-all.sh` checks secrets, shell syntax, docs, diffs and all five package suites. |
| App, integration or release | `./scripts/verify-all.sh --build` adds a Release build and Debug `CCXTests`. |

Add regression tests in the affected package or `AppTests/`. For privacy and idle changes cover denial,
cancellation and teardown in `LocalClipboardTests`, `SnipHistoryStartupTests` or `AppUpdaterTests` as applicable.
Use the host for signing, Metal toolchain access, host tests and LaunchServices. If SwiftPM reports a manifest
error, check for denied Clang module cache writes. Report sandbox failures separately from test failures and
state what remains unverified.

## Build, install and release

- Use full Xcode with a macOS 26+ SDK and XcodeGen. Keep `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`
  in `project.yml`. Never edit generated `CCX.xcodeproj`. Skip builds and restarts for documentation alone.
  `./scripts/build-and-run.sh --release --build-only --no-bump` compiles without replacing or launching CCX.
- `./scripts/build-and-run.sh --release` increments the build after compilation, quits the running app,
  installs `/Applications/CCX.app` and launches it. `--no-install` still quits and relaunches. `--build-only` alone
  still bumps the build. Protect active work and unsaved pins before restarting. Verify the installed version,
  signature, designated requirement and pinned manifest key when replacing a signed build.
- Use Developer ID Application or Apple Development for permission tests. The script can fall back to ad-hoc
  signing, which is unsuitable for TCC tests. Let it detect the team or supply the certificate OU through
  `DEVELOPMENT_TEAM` or untracked `Config/LocalSigning.xcconfig`.
  Keep `com.lizhichaox.ccx`, `LSUIElement`, accessory activation, high-resolution support,
  non-sandboxed entitlements and all three capture usage descriptions. Relaunch after the first screen recording grant.
- For releases use `./scripts/bump-version.sh patch` for fixes, `minor` for new capabilities and `major` for breaking
  changes. Check the previous summary still fits the history row in both languages.
  Use `scripts/package-release.sh` for Universal `arm64` and `x86_64` distribution.
- Enable coverage only for the host test action in `verify-all.sh`. Scheme-wide coverage also instruments normal
  builds and embeds local paths. Keep `scripts/check-release-binary.sh` in both Release build paths.
- Preserve `AppUpdateURLPolicy` checks on redirects. Test both allowed repository owners and the pinned numeric
  API path. Keep SHA-256, pinned Ed25519 when configured, pre-extraction ZIP validation, Developer ID, bundle and
  team identity, Hardened Runtime, entitlements, trusted timestamp, notarization and post-exit ownership and
  signature checks. Fail closed on verification errors.

## Repository discipline

- Keep documentation, code comments and commits in English. Preserve unrelated edits. Never modify sibling repositories.
  Make atomic commits. Keep checks local and add no GitHub Actions workflows unless requested.
- Enable `git config core.hooksPath .githooks` once per clone. Keep `.env` and `Config/LocalSigning.xcconfig` untracked.
  Do not push, publish or upload artifacts without authorization.
