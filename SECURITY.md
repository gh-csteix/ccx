# Security and privacy

CCX supports the latest release in the current minor series on macOS 15 and later, on Apple silicon and Intel.
Earlier releases do not receive separate security patches.

## Report a vulnerability

Send a [private vulnerability report](https://github.com/gh-csteix/ccx/security/advisories/new).
Keep sensitive details out of public issues. Include the CCX version and build, macOS version, steps to
reproduce, expected behavior and impact. Use synthetic examples. Remove private captures, clipboard data,
personal paths, credentials and signing material from attachments.

## What stays on this Mac

CCX uses ScreenCaptureKit for capture and Apple Vision for OCR. Image editing, pin display, audio mixing
and video encoding run locally. CCX has no account service, analytics, telemetry, built-in crash reporter
or content upload endpoint. Capture and recording logs use fixed messages that omit user content, coordinates,
window IDs, frame dimensions, timing and raw system errors.

Screen recording permission enables capture. Accessibility is optional for element detection, automatic scrolling
and intercepting pinch gestures over pins. Microphone permission applies to narration. The app runs outside the
macOS App Sandbox. Permission resets target CCX's own bundle ID. Relaunch and reset helpers use a restricted
environment. OS diagnostics, keyboard services and other apps have separate privacy controls.

### Clipboard and history

- CCX requests `.currentHostOnly` for clipboard writes, including OCR, selected text, colors and recording files.
  **Private Clipboard** defaults on and adds `org.nspasteboard.TransientType` and `org.nspasteboard.ConcealedType`.
  These markers ask other apps to skip an item. Apps with clipboard access can ignore them.
- The menu reads advertised types for external items. Explicit pinning resolves the content and skips items with
  either private marker. Annotation editors disable automatic text completion and Writing Tools.
- OCR and recording copies check for newer clipboard revisions before replacing content. **Clear Snip History**
  in Settings clears a clipboard item only while CCX still owns it. The explicit **Clear clipboard** command
  clears the system clipboard regardless of origin. See [all clearing controls](README.md#privacy-and-storage).
- **Clear on Quit** keeps snip history in memory. **Don't Save** disables it. Selecting either removes disk-backed
  snip history. On normal quit both also clear temporary clipboard recordings and any clipboard item still
  owned by CCX. These modes allow temporary files during recording and file copying.
- Up to five recently closed pins can be reopened within the session, subject to memory limits. This list is
  independent of Recent Snips. Clear Snip History in Settings also clears the reopen list.

### Local files and cleanup

| Location | Contents and lifetime |
| --- | --- |
| `~/Library/Caches/com.lizhichaox.ccx/RecentSnips` | Cache for Keep Last 20 and Clear After 24h. Includes a metadata index, PNG originals and optional previews. |
| `$TMPDIR/CCXRecordings` | Temporary outputs and writer staging. Launch cleanup targets inactive entries older than one hour. |
| `$TMPDIR/CCXPasteboard` | Temporary recording files used by Copy File. Cleanup retains at most three and applies the selected retention policy. |
| `$TMPDIR/CCXUpdates` | Private update staging. CCX cleans up unused staging on termination and prunes stale directories. |
| `~/Pictures` and `~/Movies/CCX` | Default Quick Save locations. Saved exports remain until you remove them. |

**Expiration.** Under Clear After 24h, CCX schedules the earliest pending expiration and rechecks on wake,
clock changes and relaunch. Expired snips are skipped before decoding. Clipboard recordings have their own
deadline even when there are no snips. Cleanup depends on CCX running and the file system accepting removal.
Caches can disappear earlier. CCX does not promise secure erasure or removal of backups.

**Previews.** Large snips can use a preview of at most 160 pixels per side and 128 KiB. CCX checks the original
file version and the preview's SHA-256 digest against the index. It needs the original to copy, pin, recognize
or export a snip. Expiration, eviction and history clearing remove corresponding previews.

**File access.** Private storage uses directory descriptors, no-follow opens, ownership checks and restrictions
on hard links. Private directories use `0700` and files use `0600`. The GIF spool requests `F_NOCACHE` and
unlinks its file while keeping the descriptor open. Exported PNGs and recordings use owner-only modes on
supporting volumes, including replacement files. File modes provide no encryption or isolation from processes
running as the same user. File system ACLs and backup services can affect who has access.

**Destinations.** CCX checks remembered destinations and clipboard file imports against local mounts, known cloud
roots, symlinks, file placeholders and macOS ubiquitous item metadata. An explicit Save As can write to a share
or synced folder. CCX cannot identify every third-party sync location or control a file after export.

## Update verification

The default is **Offline**, including when a preference is absent, unrecognized or from the legacy updater.
Offline disables checks, downloads and installation. Switching back cancels update work and clears prepared
updates. Manual checks require a click. Only the [automatic modes](README.md#updates) schedule daily checks.

When enabled, the updater uses an ephemeral HTTPS session, a fixed `CCX-Updater` user agent and no cookie,
credential or URL cache storage. GitHub can see the source IP and requested release paths. Requests contain
no screenshots, recognized text, file paths from the user's Mac, clipboard contents or recordings.

1. **Source.** Update checks and release links use `gh-csteix/ccx` directly. `AppUpdateURLPolicy` accepts
   the latest-release API paths for that name, the previous `lizhichaox/ccx` and repository ID `1467289876`. It checks request,
   redirect and response URLs against the allowed GitHub hosts and paths. Redirects are limited to five.
   Asset and manifest fetches cannot redirect to the API. An invalid local version disables updates.
   Only newer versions qualify.
2. **Manifest and download.** When `CCXManifestSigningPublicKey` is pinned, CCX verifies the detached Ed25519
   signature `SHA256SUMS.txt.sig` over the exact bytes of `SHA256SUMS.txt` before downloading the ZIP.
   Missing or invalid signatures fail verification in pinned builds. CCX always verifies the archive against
   an unambiguous SHA-256 entry using a streaming hash.
3. **Archive.** Before extraction, CCX checks entry paths, normalized and case-insensitive collisions, file
   types, permissions, local header spans and size limits. It rejects symlinks, ZIP64, unsupported extra fields,
   overlaps and unaccounted bytes. DEFLATE validation is streamed. Extraction runs with a timeout.
4. **App identity.** CCX checks the Developer ID chain, bundle ID, team, expected version, Hardened Runtime,
   permitted entitlements, trusted timestamp and Apple notarization. It rejects explicit revocation and
   cryptographic failures. An unreachable revocation service can trigger offline signature verification.
5. **Replacement.** CCX rechecks the app before staging beside the target. After exit, a helper verifies
   ownership and the signed app requirement, including version and forbidden entitlements, before replacement.
   An unwritable or translocated installation can require manual replacement in Applications.

## Release packaging

Use a Developer ID Application identity and the certificate's team OU. Configure local settings from
[the signing example](Config/LocalSigning.xcconfig.example). Keep `.env`, `Config/LocalSigning.xcconfig`,
credentials and private keys untracked. Use regular, non-symlink files with `0600` or `0400` permissions for
the notarization environment file, API key and manifest signing key.

- Run `./scripts/verify-all.sh --build` before packaging. Enable the [local Git checks](README.md#building-from-source)
  to scan staged and pushed changes. `./scripts/check-secrets.sh --all` audits tracked files.
- Coverage is enabled explicitly for host tests. Both local Release builds and packaging run
  `scripts/check-release-binary.sh` to reject LLVM coverage markers and common local build paths
  in the executable before installation or notarization. Xcode strips the debug map before signing.
  Notarized builds retain the matching dSYM in a private directory under `.build/`. It can contain source paths.
  Keep it local and out of the release assets.
- `./scripts/package-release.sh` builds signed universal DMG and ZIP artifacts and a checksum manifest by default.
  Use a fresh `--out-dir` for each version. Packaging does not publish a release.
- For notarization, choose `--notarize <keychain-profile>` or `--notarize-env`. Both submit artifacts to Apple,
  staple accepted tickets and require Gatekeeper assessment. Ad-hoc builds are for local packaging tests only.
- For pinned updates set `CCX_MANIFEST_SIGNING_PUBLIC_KEY` to the base64 Ed25519 public key. Supply the private
  key locally through `--sign-manifest-key <path>` or `CCX_MANIFEST_SIGNING_KEY`. The script checks the key pair
  when a pin is embedded and a key is supplied. Verify the detached signature against the **previously distributed**
  app's pin, both artifact hashes and the extracted app before publishing the archives, manifest and signature together.
