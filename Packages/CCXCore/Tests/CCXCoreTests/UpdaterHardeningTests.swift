import CryptoKit
import Darwin
import Foundation
import Security
@testable import CCXCore
import XCTest

private final class UpdaterHardeningMockTransport: AppUpdateTransport, @unchecked Sendable {
    enum FetchOutcome: Sendable {
        case data(Data)
        case error(Error)
    }

    enum DownloadOutcome: Sendable {
        case data(Data)
        case error(Error)
    }

    private let lock = NSLock()
    private var fetchRoutes: [URL: FetchOutcome] = [:]
    private var downloadRoutes: [URL: DownloadOutcome] = [:]
    private(set) var fetchedURLs: [URL] = []
    private(set) var downloadedURLs: [URL] = []

    func stubFetch(url: URL, outcome: FetchOutcome) {
        lock.withLock { fetchRoutes[url] = outcome }
    }

    func stubDownload(url: URL, outcome: DownloadOutcome) {
        lock.withLock { downloadRoutes[url] = outcome }
    }

    var fetchCount: Int { lock.withLock { fetchedURLs.count } }
    var downloadCount: Int { lock.withLock { downloadedURLs.count } }

    func fetchData(from url: URL, maxBytes: Int, userAgent: String) async throws -> Data {
        let outcome = lock.withLock { () -> FetchOutcome? in
            fetchedURLs.append(url)
            return fetchRoutes[url]
        }
        guard let outcome else { throw AppUpdateError.networkUnavailable }
        switch outcome {
        case .data(let data):
            guard data.count <= maxBytes else { throw AppUpdateError.responseTooLarge }
            return data
        case .error(let error):
            throw error
        }
    }

    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let outcome = lock.withLock { () -> DownloadOutcome? in
            downloadedURLs.append(url)
            return downloadRoutes[url]
        }
        guard let outcome else { throw AppUpdateError.networkUnavailable }
        switch outcome {
        case .data(let data):
            guard Int64(data.count) <= maxBytes else { throw AppUpdateError.responseTooLarge }
            try data.write(to: destinationURL, options: .atomic)
            onProgress(1.0)
        case .error(let error):
            throw error
        }
    }
}

private final class LockedTestValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

final class UpdaterHardeningTests: XCTestCase {
    private var tempDirectories: [URL] = []
    private var createdSuites: [String] = []

    override func tearDown() {
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        for suite in createdSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        createdSuites.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ccx-upd-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func makeTestUserDefaults() -> UserDefaults {
        let suite = "com.lizhichaox.ccx.tests.updhardening.\(UUID().uuidString)"
        createdSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeReleaseJSON(version: String = "0.14.0") throws -> Data {
        let payload: [String: Any] = [
            "tag_name": "v\(version)",
            "html_url": "https://github.com/lizhichaox/ccx/releases/tag/v\(version)",
            "draft": false,
            "prerelease": false,
            "body": "Security hardening release.",
            "published_at": "2026-12-07T00:00:00Z",
            "assets": [
                [
                    "name": "CCX-\(version)-macOS-universal.zip",
                    "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v\(version)/CCX-\(version)-macOS-universal.zip",
                    "size": 1024,
                ],
                [
                    "name": "SHA256SUMS.txt",
                    "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v\(version)/SHA256SUMS.txt",
                    "size": 128,
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    func testLoadPinnedManifestPublicKeyFiltersMissingBlankAndPlaceholders() {
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: nil))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: [:]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": 123]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": ""]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "   \n\t  "]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "REPLACE_ME"]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "replace_me_with_key"]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "<BASE64_ED25519_PUBLIC_KEY>"]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "$(CCX_MANIFEST_SIGNING_PUBLIC_KEY)"]))
        XCTAssertNil(AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "TODO_INSERT_KEY"]))

        let validKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertEqual(
            AppUpdateManager.loadPinnedManifestPublicKey(from: ["CCXManifestSigningPublicKey": "  \(validKey)\n"]),
            validKey
        )
    }

    private struct PipelineCounts: Sendable {
        let extractCount = LockedTestValue(0)
        let verifyCount = LockedTestValue(0)
        let installCount = LockedTestValue(0)
        let terminateCount = LockedTestValue(0)
    }

    @MainActor
    private func makeOptInManager(
        defaults: UserDefaults, transport: UpdaterHardeningMockTransport, counts: PipelineCounts
    ) throws -> AppUpdateManager {
        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let zipBytes = Data("mock-ccx-0.14.0-archive".utf8)
        let zipSHA256 = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
        let checksumsData = Data("\(zipSHA256)  CCX-0.14.0-macOS-universal.zip\n".utf8)

        transport.stubFetch(url: AppUpdateURLPolicy.latestReleaseAPIURL, outcome: .data(try makeReleaseJSON()))
        transport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.14.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        transport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.14.0/CCX-0.14.0-macOS-universal.zip")!,
            outcome: .data(zipBytes)
        )

        return AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            manifestSigningPublicKeyBase64: nil,
            transport: transport,
            idleInstallDebounceInterval: 0.02,
            extractHandler: { _, destinationDir in
                counts.extractCount.value += 1
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in counts.verifyCount.value += 1 },
            installHandler: { _, _, cleanupDir, _ in
                counts.installCount.value += 1
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { true },
            terminateHandler: { counts.terminateCount.value += 1 }
        )
    }

    @MainActor
    func testOptedInBackgroundCheckOnlySurfacesAvailableUntilExplicitInstallOrOptIn() async throws {
        let defaults = makeTestUserDefaults()
        let transport = UpdaterHardeningMockTransport()
        let counts = PipelineCounts()
        let manager = try makeOptInManager(defaults: defaults, transport: transport, counts: counts)
        XCTAssertEqual(manager.updateMode, .offline)
        manager.checkForUpdatesInBackgroundIfDue()
        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 0)
        manager.updateMode = .autoCheck
        XCTAssertTrue(manager.automaticallyChecksForUpdates)
        XCTAssertFalse(manager.automaticallyInstallsUpdates)

        // Background check fetches ONLY release metadata; never downloads ZIP, extracts, or restarts on idle.
        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()

        guard case .available(let release) = manager.state else {
            return XCTFail("Expected .available in check-only mode, got \(manager.state)")
        }
        XCTAssertEqual(release.version, AppSemanticVersion(major: 0, minor: 14, patch: 0))
        XCTAssertEqual(transport.fetchCount, 1)
        XCTAssertEqual(transport.downloadCount, 0)
        XCTAssertEqual(counts.extractCount.value, 0)
        XCTAssertEqual(counts.verifyCount.value, 0)
        XCTAssertEqual(counts.terminateCount.value, 0)

        manager.notifyActivityStateChanged()
        try await Task.sleep(for: .milliseconds(60))
        await manager.waitForIdleInstallTask()
        XCTAssertEqual(counts.terminateCount.value, 0)
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())

        // Opting into automaticallyInstallsUpdates persists and immediately pre-downloads from .available.
        manager.updateMode = .autoInstall
        XCTAssertEqual(defaults.string(forKey: AppUpdateManager.updateModeKey), AppUpdateMode.autoInstall.rawValue)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.downloadCount, 1)
        XCTAssertEqual(counts.extractCount.value, 1)
        XCTAssertEqual(counts.verifyCount.value, 1)

        // Wait for idle auto-install to request termination.
        await manager.waitForIdleInstallTask()
        XCTAssertEqual(counts.terminateCount.value, 1)
        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(counts.installCount.value, 1)

        // Reloading from UserDefaults preserves opted-in automaticallyInstallsUpdates = true.
        let reloaded = AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
            manifestSigningPublicKeyBase64: nil,
            transport: transport
        )
        XCTAssertTrue(reloaded.automaticallyInstallsUpdates)
    }

    @MainActor
    func testCleanupUninstalledStagingOnTerminateRemovesPreparedAndInFlightDirectories() async throws {
        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let zipBytes = Data("mock-ccx-0.14.0-staging-cleanup".utf8)
        let zipSHA256 = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
        let checksumsData = Data("\(zipSHA256)  CCX-0.14.0-macOS-universal.zip\n".utf8)

        let transport = UpdaterHardeningMockTransport()
        transport.stubFetch(url: AppUpdateURLPolicy.latestReleaseAPIURL, outcome: .data(try makeReleaseJSON()))
        transport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.14.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        transport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.14.0/CCX-0.14.0-macOS-universal.zip")!,
            outcome: .data(zipBytes)
        )

        // 1. Prepared update staging directory is removed synchronously on terminate cleanup.
        let preparedStagingDir = LockedTestValue<URL?>(nil)
        let manager1 = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            manifestSigningPublicKeyBase64: nil,
            transport: transport,
            extractHandler: { _, destinationDir in
                preparedStagingDir.value = destinationDir.deletingLastPathComponent()
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            canInstallSilentlyNow: { false }
        )
        manager1.updateMode = .autoInstall
        manager1.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager1.waitForActiveTask()

        let staged1 = try XCTUnwrap(preparedStagingDir.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged1.path))
        manager1.cleanupUninstalledStagingOnTerminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged1.path))
        XCTAssertNil(manager1.preparedUpdate)
        if case .available = manager1.state {
            // expected
        } else {
            XCTFail("Expected .available after cleanupUninstalledStagingOnTerminate, got \(manager1.state)")
        }

        // 2. In-flight staging directory is synchronously cancelled and removed on terminate cleanup.
        let enteredExtract = DispatchSemaphore(value: 0)
        let releaseExtract = DispatchSemaphore(value: 0)
        let inFlightDir = LockedTestValue<URL?>(nil)
        let manager2 = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            manifestSigningPublicKeyBase64: nil,
            transport: transport,
            extractHandler: { _, destinationDir in
                inFlightDir.value = destinationDir.deletingLastPathComponent()
                enteredExtract.signal()
                _ = releaseExtract.wait(timeout: .now() + 5)
                throw AppUpdateError.cancelled
            },
            verifyHandler: { _, _, _, _ in },
            canTerminateNow: { true }
        )
        manager2.updateMode = .manual
        manager2.checkForUpdates(userInitiated: true)
        await manager2.waitForActiveTask()
        manager2.installAvailableUpdate()

        let gotExtract = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredExtract.wait(timeout: .now() + 5) == .success)
            }
        }
        XCTAssertTrue(gotExtract)
        let staged2 = try XCTUnwrap(inFlightDir.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged2.path))

        manager2.cleanupUninstalledStagingOnTerminate()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged2.path))
        XCTAssertNil(manager2.inFlightStagingDirURL)

        releaseExtract.signal()
        await manager2.waitForPendingCleanupTasks()
    }

    func testTightenedURLPolicyAndSessionDelegateDeinitFDClosure() {
        // The bridge build starts at the original repository before following a transfer.
        let validAPI = URL(string: "https://api.github.com/repos/lizhichaox/ccx/releases/latest")!
        XCTAssertEqual(AppUpdateURLPolicy.latestReleaseAPIURL, validAPI)
        XCTAssertTrue(AppUpdateURLPolicy.isAllowedDownloadURL(validAPI))
        XCTAssertTrue(AppUpdateURLPolicy.isAllowedGitHubAPIURL(validAPI))
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(validAPI, destinationURL: nil, allowGitHubAPIHost: true))

        let rejectedAPIURLs = [
            "https://api.github.com/",
            "https://api.github.com/repos/lizhichaox/ccx/",
            "https://api.github.com/repos/other/repo/releases/latest",
            "https://api.github.com/repos/lizhichaox/ccx/../other/releases/latest",
            "https://api.github.com/users/lizhichaox",
        ]
        for raw in rejectedAPIURLs {
            let url = URL(string: raw)!
            XCTAssertFalse(AppUpdateURLPolicy.isAllowedDownloadURL(url), "Expected api.github.com URL rejected: \(raw)")
            XCTAssertFalse(AppUpdateURLPolicy.isAllowedGitHubAPIURL(url))
            XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(url, destinationURL: nil, allowGitHubAPIHost: true))
        }

        // Release API fetch must not redirect off api.github.com/github.com onto arbitrary *.githubusercontent.com URLs.
        let cdnURL = URL(string: "https://objects.githubusercontent.com/github-production-release-asset/12345.zip")!
        XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(cdnURL, destinationURL: nil, allowGitHubAPIHost: true))
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(cdnURL, destinationURL: nil, allowGitHubAPIHost: false))

        // *.githubusercontent.com asset URLs must have non-empty, traversal-free, control-char-free HTTPS paths.
        let rejectedCDNURLs = [
            "https://objects.githubusercontent.com",
            "https://objects.githubusercontent.com/",
            "https://objects.githubusercontent.com/a/../b.zip",
            "https://objects.githubusercontent.com/./b.zip",
            "https://release-assets.githubusercontent.com/assets/file%0a.zip",
            "https://github-releases.githubusercontent.com/assets/file%00.zip",
            "https://objects.githubusercontent.com/assets/file%1f.zip",
            "https://objects.githubusercontent.com/assets/file%7f.zip",
            "http://objects.githubusercontent.com/assets/file.zip",
        ]
        for raw in rejectedCDNURLs {
            if let url = URL(string: raw) {
                XCTAssertFalse(AppUpdateURLPolicy.isAllowedDownloadURL(url), "Expected CDN URL rejected: \(raw)")
                XCTAssertFalse(AppUpdateURLPolicy.isAllowedRepoReleaseURL(url, requireGitHubHost: false), "Expected CDN URL rejected: \(raw)")
            }
        }

        // StreamingUpdateSessionDelegate.deinit defensively closes any unclosed fileDescriptor.
        var pipeFDs: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&pipeFDs), 0)
        defer { _ = Darwin.close(pipeFDs[0]) }
        let writeFD = pipeFDs[1]
        XCTAssertNotEqual(Darwin.fcntl(writeFD, F_GETFD), -1)

        do {
            let delegate = StreamingUpdateSessionDelegate(
                destinationURL: nil,
                allowGitHubAPIHost: false,
                maxBytes: 1024,
                expectedBytesHint: nil,
                onProgress: nil,
                continuation: nil
            )
            delegate.adoptFileDescriptorForTesting(writeFD)
        }
        XCTAssertEqual(Darwin.fcntl(writeFD, F_GETFD), -1)
        XCTAssertEqual(errno, EBADF)
    }

    func testUpdateInstallerSigkillFallbackLstatCleanupAndStrengthenedPostExitRequirement() async throws {
        // 1. SIGKILL fallback terminates a child process that traps SIGTERM.
        let stubProcess = Process()
        stubProcess.executableURL = URL(fileURLWithPath: "/bin/sh")
        stubProcess.arguments = ["-c", "trap '' TERM; sleep 30"]
        stubProcess.environment = AppUpdateInstaller.sanitizedProcessEnvironment
        stubProcess.standardInput = FileHandle.nullDevice
        stubProcess.standardOutput = FileHandle.nullDevice
        stubProcess.standardError = FileHandle.nullDevice
        let sem = DispatchSemaphore(value: 0)
        stubProcess.terminationHandler = { _ in sem.signal() }
        try stubProcess.run()

        // Allow /bin/sh brief time to install its SIGTERM trap.
        try await Task.sleep(for: .milliseconds(80))
        AppUpdateInstaller.terminateProcessWithKillFallback(
            stubProcess,
            exitSemaphore: sem,
            gracePeriod: .milliseconds(120),
            killWait: .seconds(2)
        )
        XCTAssertFalse(stubProcess.isRunning)
        XCTAssertEqual(stubProcess.terminationReason, .uncaughtSignal)
        XCTAssertEqual(stubProcess.terminationStatus, SIGKILL)

        // 2. cleanupStaleStagingDirectories uses lstat (never follows symlinks to external files).
        let externalDir = try makeTempDirectory()
        let externalFile = externalDir.appendingPathComponent("fresh-target.txt")
        try Data("preserve".utf8).write(to: externalFile)

        let rootURL = AppUpdateInstaller.updatesRootDirectoryURL()
        XCTAssertTrue(PrivateFileSecurity.ensurePrivateDirectory(at: rootURL))
        let staleLink = rootURL.appendingPathComponent("update-lstat-test-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: staleLink, withDestinationURL: externalFile)
        defer { _ = Darwin.unlink(staleLink.path) }

        // Backdate the symlink itself via lutimes while leaving externalFile brand-new.
        var times = [
            timeval(tv_sec: 1_000_000, tv_usec: 0),
            timeval(tv_sec: 1_000_000, tv_usec: 0),
        ]
        XCTAssertEqual(Darwin.lutimes(staleLink.path, &times), 0)
        AppUpdateInstaller.cleanupStaleStagingDirectories(olderThan: 3_600)

        var linkStat = stat()
        XCTAssertNotEqual(Darwin.lstat(staleLink.path, &linkStat), 0, "Stale symlink must be unlinked via lstat timestamp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalFile.path))

        // 3. Strengthened post-exit requirement compiles with SecRequirementCreateWithString and enforces version + !entitlement.
        let postExitReq = try XCTUnwrap(
            AppCodeSignatureVerifier.buildPostExitDeveloperIDRequirementString(
                bundleID: "com.lizhichaox.ccx",
                teamID: "AB12CD34EF",
                expectedVersion: AppSemanticVersion(major: 0, minor: 14, patch: 0)
            )
        )
        XCTAssertTrue(postExitReq.contains("info [CFBundleShortVersionString] = \"0.14.0\""))
        XCTAssertTrue(postExitReq.contains("!(entitlement [\"com.apple.security.get-task-allow\"] exists)"))
        var compiledReq: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(postExitReq as CFString, SecCSFlags(), &compiledReq), errSecSuccess)
        XCTAssertNotNil(compiledReq)

        // End-to-end swap helper check with Mach-O executable verifying version + !get-task-allow enforcement.
        func makeMachOAdHocApp(at appURL: URL, bundleID: String, version: String, entitlements: [String: Any]) throws {
            let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
            let exe = macOS.appendingPathComponent("CCX")
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: exe.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            let plist: [String: Any] = [
                "CFBundleIdentifier": bundleID,
                "CFBundleShortVersionString": version,
                "CFBundleExecutable": "CCX",
            ]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            let entURL = appURL.deletingLastPathComponent().appendingPathComponent("ent-\(UUID().uuidString).plist")
            defer { try? FileManager.default.removeItem(at: entURL) }
            try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: entURL)
            let cs = Process()
            cs.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            cs.arguments = ["--force", "--sign", "-", "--identifier", bundleID, "--entitlements", entURL.path, appURL.path]
            cs.environment = AppUpdateInstaller.sanitizedProcessEnvironment
            try cs.run()
            cs.waitUntilExit()
            XCTAssertEqual(cs.terminationStatus, 0)
        }

        let swapDir = try makeTempDirectory()
        let targetApp = swapDir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try Data("v0.13.0".utf8).write(to: targetApp.appendingPathComponent("marker.txt"))

        let strictReq = "identifier \"com.example.ccx-strict\" and info [CFBundleShortVersionString] = \"0.14.0\" and !(entitlement [\"com.apple.security.get-task-allow\"] exists)"

        // Staged bundle with get-task-allow=true must be rejected by swap helper.
        let badEntStaged = swapDir.appendingPathComponent(".CCX-update-badent.app", isDirectory: true)
        let badCleanup = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: badCleanup) }
        try makeMachOAdHocApp(
            at: badEntStaged,
            bundleID: "com.example.ccx-strict",
            version: "0.14.0",
            entitlements: ["com.apple.security.device.audio-input": true, "com.apple.security.get-task-allow": true]
        )
        let wait1 = Process()
        wait1.executableURL = URL(fileURLWithPath: "/bin/sleep")
        wait1.arguments = ["0.08"]
        try wait1.run()
        try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
            stagedSiblingAppURL: badEntStaged,
            targetAppURL: targetApp,
            cleanupDirectoryURL: badCleanup,
            currentPID: wait1.processIdentifier,
            relaunch: false,
            designatedRequirement: strictReq
        )
        wait1.waitUntilExit()

        let deadline1 = Date().addingTimeInterval(3.0)
        while Date() < deadline1 && FileManager.default.fileExists(atPath: badEntStaged.path) {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: badEntStaged.path))
        XCTAssertEqual(try Data(contentsOf: targetApp.appendingPathComponent("marker.txt")), Data("v0.13.0".utf8))

        // Clean staged bundle with matching version and audio-input only passes and swaps cleanly.
        let goodStaged = swapDir.appendingPathComponent(".CCX-update-good.app", isDirectory: true)
        let goodCleanup = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: goodCleanup) }
        try makeMachOAdHocApp(
            at: goodStaged,
            bundleID: "com.example.ccx-strict",
            version: "0.14.0",
            entitlements: ["com.apple.security.device.audio-input": true]
        )
        let wait2 = Process()
        wait2.executableURL = URL(fileURLWithPath: "/bin/sleep")
        wait2.arguments = ["0.08"]
        try wait2.run()
        try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
            stagedSiblingAppURL: goodStaged,
            targetAppURL: targetApp,
            cleanupDirectoryURL: goodCleanup,
            currentPID: wait2.processIdentifier,
            relaunch: false,
            designatedRequirement: strictReq
        )
        wait2.waitUntilExit()

        let deadline2 = Date().addingTimeInterval(3.0)
        while Date() < deadline2 && !FileManager.default.fileExists(atPath: targetApp.appendingPathComponent("Contents/Info.plist").path) {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetApp.appendingPathComponent("Contents/Info.plist").path))
        XCTAssertEqual(AppCodeSignatureVerifier.readBundleSemanticVersion(at: targetApp), AppSemanticVersion(major: 0, minor: 14, patch: 0))
    }
}
