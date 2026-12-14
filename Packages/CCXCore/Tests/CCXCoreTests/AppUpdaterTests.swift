import AppKit
import Compression
import CryptoKit
import Darwin
import Foundation
import Security
@testable import CCXCore
import XCTest

// MARK: - Mock Transport

private final class MockAppUpdateTransport: AppUpdateTransport, @unchecked Sendable {
    enum FetchOutcome: Sendable {
        case suspend
        case data(Data)
        case error(Error)
    }

    enum DownloadOutcome: Sendable {
        case data(Data, progressSteps: [Double])
        case error(Error)
    }

    private let lock = NSLock()
    private var fetchRoutes: [URL: FetchOutcome] = [:]
    private var downloadRoutes: [URL: DownloadOutcome] = [:]
    private(set) var fetchedURLs: [URL] = []
    private(set) var downloadedURLs: [URL] = []

    func stubFetch(url: URL, outcome: FetchOutcome) {
        lock.withLock {
            fetchRoutes[url] = outcome
        }
    }

    func stubDownload(url: URL, outcome: DownloadOutcome) {
        lock.withLock {
            downloadRoutes[url] = outcome
        }
    }

    var fetchCount: Int {
        lock.withLock { fetchedURLs.count }
    }

    var downloadCount: Int {
        lock.withLock { downloadedURLs.count }
    }

    func fetchData(from url: URL, maxBytes: Int, userAgent: String) async throws -> Data {
        let outcome: FetchOutcome? = lock.withLock {
            fetchedURLs.append(url)
            return fetchRoutes[url]
        }
        guard let outcome else {
            throw AppUpdateError.networkUnavailable
        }
        switch outcome {
        case .suspend:
            try await Task.sleep(for: .seconds(5))
            throw AppUpdateError.networkUnavailable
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
        let outcome: DownloadOutcome? = lock.withLock {
            downloadedURLs.append(url)
            return downloadRoutes[url]
        }
        guard let outcome else {
            throw AppUpdateError.networkUnavailable
        }
        switch outcome {
        case .data(let data, let progressSteps):
            guard Int64(data.count) <= maxBytes else { throw AppUpdateError.responseTooLarge }
            for step in progressSteps {
                onProgress(step)
            }
            try data.write(to: destinationURL, options: .atomic)
            onProgress(1.0)
        case .error(let error):
            throw error
        }
    }
}

private final class AtomicBox<Value: Sendable>: @unchecked Sendable {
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

// MARK: - Unit Tests

final class AppUpdaterTests: XCTestCase {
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
            .appendingPathComponent("CCXAppUpdaterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func makeTestUserDefaults(mode: AppUpdateMode? = .autoCheck) -> UserDefaults {
        let suite = "com.lizhichaox.ccx.tests.\(UUID().uuidString)"
        createdSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        // The mock transport tests below exercise an explicitly enabled updater.
        if let mode { defaults.set(mode.rawValue, forKey: AppUpdateManager.updateModeKey) }
        return defaults
    }

    private func makeReleaseJSON(
        tagName: String = "v0.5.0",
        htmlURL: String = "https://github.com/lizhichaox/ccx/releases/tag/v0.5.0",
        draft: Bool = false,
        prerelease: Bool = false,
        body: String = "  Added native in-app updater.  ",
        publishedAt: String = "2026-11-24T05:00:00Z",
        assets: [[String: Any]]? = nil
    ) throws -> Data {
        let defaultAssets: [[String: Any]] = [
            [
                "name": "CCX-0.5.0-macOS-universal.zip",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip",
                "size": 12_345_678,
            ],
            [
                "name": "CCX-0.5.0-macOS-universal.dmg",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.dmg",
                "size": 14_000_000,
            ],
            [
                "name": "SHA256SUMS.txt",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt",
                "size": 256,
            ],
        ]
        let payload: [String: Any] = [
            "tag_name": tagName,
            "html_url": htmlURL,
            "draft": draft,
            "prerelease": prerelease,
            "body": body,
            "published_at": publishedAt,
            "assets": assets ?? defaultAssets,
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    // MARK: 1. AppSemanticVersion

    func testSemanticVersionParsingAndOrdering() {
        XCTAssertEqual(AppSemanticVersion(parsing: "0.4.4"), AppSemanticVersion(major: 0, minor: 4, patch: 4))
        XCTAssertEqual(AppSemanticVersion(parsing: "v0.5.0"), AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertEqual(AppSemanticVersion(parsing: "  V1.2 \n"), AppSemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(AppSemanticVersion(parsing: "v0.5.0")?.description, "0.5.0")

        // Rejected formats
        XCTAssertNil(AppSemanticVersion(parsing: ""))
        XCTAssertNil(AppSemanticVersion(parsing: "v"))
        XCTAssertNil(AppSemanticVersion(parsing: "vv0.5.0"))
        XCTAssertNil(AppSemanticVersion(parsing: "0.5.0-beta.1"))
        XCTAssertNil(AppSemanticVersion(parsing: "1.2.3+build.4"))
        XCTAssertNil(AppSemanticVersion(parsing: "abc"))
        XCTAssertNil(AppSemanticVersion(parsing: "1"))
        XCTAssertNil(AppSemanticVersion(parsing: "1.2.3.4"))
        XCTAssertNil(AppSemanticVersion(parsing: "1..2"))
        XCTAssertNil(AppSemanticVersion(parsing: ".1.2"))
        XCTAssertNil(AppSemanticVersion(parsing: "1.2."))
        XCTAssertNil(AppSemanticVersion(parsing: "-1.2.3"))

        // Ordering
        XCTAssertLessThan(AppSemanticVersion(major: 0, minor: 4, patch: 4), AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertLessThan(AppSemanticVersion(major: 0, minor: 9, patch: 9), AppSemanticVersion(major: 0, minor: 10, patch: 0))
        XCTAssertLessThan(AppSemanticVersion(major: 0, minor: 5, patch: 0), AppSemanticVersion(major: 1, minor: 0, patch: 0))
    }

    // MARK: 2. AppUpdateURLPolicy

    func testURLPolicyAllowlistAndRejections() {
        let allowed = [
            "https://api.github.com/repos/lizhichaox/ccx/releases/latest",
            "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip",
            "https://objects.githubusercontent.com/github-production-release-asset-2e65be/test.zip",
            "https://release-assets.githubusercontent.com/assets/test.zip",
            "https://github-releases.githubusercontent.com/12345/test.zip",
        ]
        for raw in allowed {
            XCTAssertTrue(AppUpdateURLPolicy.isAllowedDownloadURL(URL(string: raw)!), "Expected allowed: \(raw)")
        }

        let rejected = [
            "http://github.com/lizhichaox/ccx/releases/latest",
            "http://objects.githubusercontent.com/test.zip",
            "https://raw.githubusercontent.com/lizhichaox/ccx/main/README.md",
            "https://gist.githubusercontent.com/attacker/12345/raw/evil.zip",
            "https://user-images.githubusercontent.com/12345/evil.zip",
            "https://cdn-1.githubusercontent.com/asset.zip",
            "https://evilgithub.com/lizhichaox/ccx/releases/latest",
            "https://github.com.evil.example/test.zip",
            "https://evilgithubusercontent.com/test.zip",
            "https://example.com/CCX.zip",
            "https://user:pass@github.com/lizhichaox/ccx/releases/latest",
            "https://user@objects.githubusercontent.com/test.zip",
            "https://.githubusercontent.com/test.zip",
            "https://githubusercontent.com/test.zip",
            "https://github.com:8443/lizhichaox/ccx/releases/latest",
            "file:///Applications/CCX.app",
        ]
        for raw in rejected {
            if let url = URL(string: raw) {
                XCTAssertFalse(AppUpdateURLPolicy.isAllowedDownloadURL(url), "Expected rejected: \(raw)")
            }
        }
    }

    // MARK: 3. GitHubReleaseParser

    func testReleaseParserNewerReleaseSuccess() throws {
        let data = try makeReleaseJSON()
        let result = try GitHubReleaseParser.parseLatestRelease(
            data: data,
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4)
        )

        guard case .updateAvailable(let info) = result else {
            return XCTFail("Expected .updateAvailable, got \(result)")
        }
        XCTAssertEqual(info.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertEqual(info.tagName, "v0.5.0")
        XCTAssertEqual(info.zipAssetName, "CCX-0.5.0-macOS-universal.zip")
        XCTAssertEqual(info.zipAssetSize, 12_345_678)
        XCTAssertNotNil(info.dmgDownloadURL)
        XCTAssertEqual(info.releaseNotes, "Added native in-app updater.")
        XCTAssertNotNil(info.publishedAt)
    }

    func testUpdateEntryPointsUseCurrentRepositoryWithoutRedirects() {
        let releases = "https://github.com/gh-csteix/ccx/releases"
        XCTAssertEqual(AppUpdateURLPolicy.latestReleaseAPIURL.absoluteString,
                       "https://api.github.com/repos/gh-csteix/ccx/releases/latest")
        XCTAssertEqual(AppUpdateURLPolicy.releasesPageURL.absoluteString, "\(releases)/latest")
    }

    func testRepositoryTransferSupportsBothReleaseOwnersAndPinnedAPIRedirect() throws {
        for owner in ["lizhichaox", "gh-csteix"] {
            let root = "https://github.com/\(owner)/ccx/releases"
            let names = ["CCX-0.5.0-macOS-universal.zip", "CCX-0.5.0-macOS-universal.dmg",
                         "SHA256SUMS.txt", "SHA256SUMS.txt.sig"]
            let assets: [[String: Any]] = names.map { name in
                ["name": name, "browser_download_url": "\(root)/download/v0.5.0/\(name)", "size": 64]
            }
            let data = try makeReleaseJSON(htmlURL: "\(root)/tag/v0.5.0", assets: assets)
            let result = try GitHubReleaseParser.parseLatestRelease(
                data: data, currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4)
            )
            guard case .updateAvailable(let info) = result else {
                return XCTFail("Missing release under \(owner)")
            }
            XCTAssertEqual(info.releaseURL.absoluteString, "\(root)/tag/v0.5.0")
            let urls = [info.zipDownloadURL, try XCTUnwrap(info.dmgDownloadURL),
                        info.checksumsDownloadURL, try XCTUnwrap(info.checksumsSignatureDownloadURL)]
            for (name, url) in zip(names, urls) {
                XCTAssertEqual(url.absoluteString, "\(root)/download/v0.5.0/\(name)")
                XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(
                    url, destinationURL: nil, allowGitHubAPIHost: false
                ))
            }
        }

        for path in ["repos/lizhichaox/ccx", "repos/gh-csteix/ccx", "repositories/1467289876"] {
            let api = try XCTUnwrap(URL(string: "https://api.github.com/\(path)/releases/latest"))
            XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(
                api, destinationURL: nil, allowGitHubAPIHost: true
            ))
            XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(
                api, destinationURL: nil, allowGitHubAPIHost: false
            ))
        }
    }

    func testRepositoryTransferRejectsOtherRepositoriesAndUnexpectedAPIPaths() throws {
        for path in ["repositories/1467289877/releases/latest", "repositories/1467289876/contents",
                     "repos/gh-csteix/ccx-extra/releases/latest", "repos/gh-csteix/ccx/issues",
                     "repos/gh-csteix/ccx/releases/latest/other", "repos/gh-csteix/other/releases/latest"] {
            let url = try XCTUnwrap(URL(string: "https://api.github.com/\(path)"))
            XCTAssertFalse(AppUpdateURLPolicy.isAllowedGitHubAPIURL(url), path)
        }
        for path in ["gh-csteix/ccx-extra/releases/latest", "gh-csteix/ccx/issues/1",
                     "gh-csteix/ccx/releases/%2Fother", "other/ccx/releases/latest"] {
            let url = try XCTUnwrap(URL(string: "https://github.com/\(path)"))
            XCTAssertFalse(AppUpdateURLPolicy.isAllowedRepoReleaseURL(url, requireGitHubHost: false), path)
        }
    }

    func testReleaseParserEqualOlderDraftAndPrerelease() throws {
        let data = try makeReleaseJSON(tagName: "v0.5.0")

        let equalResult = try GitHubReleaseParser.parseLatestRelease(
            data: data,
            currentVersion: AppSemanticVersion(major: 0, minor: 5, patch: 0)
        )
        XCTAssertEqual(equalResult, .upToDate(latestVersion: AppSemanticVersion(major: 0, minor: 5, patch: 0)))

        let olderResult = try GitHubReleaseParser.parseLatestRelease(
            data: data,
            currentVersion: AppSemanticVersion(major: 0, minor: 6, patch: 0)
        )
        XCTAssertEqual(olderResult, .upToDate(latestVersion: AppSemanticVersion(major: 0, minor: 5, patch: 0)))

        let draftData = try makeReleaseJSON(draft: true)
        XCTAssertEqual(
            try GitHubReleaseParser.parseLatestRelease(data: draftData, currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4)),
            .upToDate(latestVersion: nil)
        )

        let prereleaseData = try makeReleaseJSON(prerelease: true)
        XCTAssertEqual(
            try GitHubReleaseParser.parseLatestRelease(data: prereleaseData, currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4)),
            .upToDate(latestVersion: nil)
        )
    }

    func testReleaseParserFailsClosedOnMissingAssetsUntrustedURLAndOversizedAsset() throws {
        let current = AppSemanticVersion(major: 0, minor: 4, patch: 4)

        // Missing SHA256SUMS.txt
        let missingChecksums = try makeReleaseJSON(assets: [
            [
                "name": "CCX-0.5.0-macOS-universal.zip",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip",
                "size": 1024,
            ],
        ])
        XCTAssertThrowsError(try GitHubReleaseParser.parseLatestRelease(data: missingChecksums, currentVersion: current)) { error in
            XCTAssertEqual(error as? AppUpdateError, .missingReleaseAssets)
        }

        // Missing zip
        let missingZip = try makeReleaseJSON(assets: [
            [
                "name": "SHA256SUMS.txt",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt",
                "size": 128,
            ],
        ])
        XCTAssertThrowsError(try GitHubReleaseParser.parseLatestRelease(data: missingZip, currentVersion: current)) { error in
            XCTAssertEqual(error as? AppUpdateError, .missingReleaseAssets)
        }

        // Untrusted download URL
        let untrustedAsset = try makeReleaseJSON(assets: [
            [
                "name": "CCX-0.5.0-macOS-universal.zip",
                "browser_download_url": "https://evil.example.com/CCX-0.5.0-macOS-universal.zip",
                "size": 1024,
            ],
            [
                "name": "SHA256SUMS.txt",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt",
                "size": 128,
            ],
        ])
        XCTAssertThrowsError(try GitHubReleaseParser.parseLatestRelease(data: untrustedAsset, currentVersion: current)) { error in
            XCTAssertEqual(error as? AppUpdateError, .untrustedURL)
        }

        // Oversized asset
        let oversizedAsset = try makeReleaseJSON(assets: [
            [
                "name": "CCX-0.5.0-macOS-universal.zip",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip",
                "size": GitHubReleaseParser.maxArchiveBytes + 1,
            ],
            [
                "name": "SHA256SUMS.txt",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt",
                "size": 128,
            ],
        ])
        XCTAssertThrowsError(try GitHubReleaseParser.parseLatestRelease(data: oversizedAsset, currentVersion: current)) { error in
            XCTAssertEqual(error as? AppUpdateError, .responseTooLarge)
        }
    }

    func testReleaseParserRejectsSpoofedReleaseHTMLURL() throws {
        let current = AppSemanticVersion(major: 0, minor: 4, patch: 4)
        let spoofedURLs = [
            "https://github.com/other/repo/releases/tag/v0.5.0",
            "https://github.com/lizhichaox/ccx/issues/1",
            "https://github.com/lizhichaox/ccx/releases/../../other/repo/releases/tag/v0.5.0",
            "https://api.github.com/lizhichaox/ccx/releases/tag/v0.5.0",
        ]
        for htmlURL in spoofedURLs {
            let data = try makeReleaseJSON(htmlURL: htmlURL)
            XCTAssertThrowsError(
                try GitHubReleaseParser.parseLatestRelease(data: data, currentVersion: current),
                "Expected spoofed html_url to be rejected: \(htmlURL)"
            ) { error in
                XCTAssertEqual(error as? AppUpdateError, .untrustedURL)
            }
        }

        // Cross-repo asset download URL on github.com must also be rejected.
        let spoofedAssetRepo = try makeReleaseJSON(assets: [
            [
                "name": "CCX-0.5.0-macOS-universal.zip",
                "browser_download_url": "https://github.com/other/repo/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip",
                "size": 1024,
            ],
            [
                "name": "SHA256SUMS.txt",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt",
                "size": 128,
            ],
        ])
        XCTAssertThrowsError(try GitHubReleaseParser.parseLatestRelease(data: spoofedAssetRepo, currentVersion: current)) { error in
            XCTAssertEqual(error as? AppUpdateError, .untrustedURL)
        }
    }

    // MARK: 4. AppUpdateChecksumVerifier

    func testChecksumParsingAndFileVerification() throws {
        let dir = try makeTempDirectory()
        let fileURL = dir.appendingPathComponent("CCX-0.5.0-macOS-universal.zip")
        let payload = Data("CCX verified release archive bytes".utf8)
        try payload.write(to: fileURL)

        let expectedHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let computed = try AppUpdateChecksumVerifier.sha256Hex(ofFileAt: fileURL)
        XCTAssertEqual(computed, expectedHash)

        // Two-space, asterisk, and ./ prefix formats
        let manifestStandard = "\(expectedHash.uppercased())  CCX-0.5.0-macOS-universal.zip\n"
        XCTAssertEqual(
            AppUpdateChecksumVerifier.parseExpectedSHA256(forAssetName: "CCX-0.5.0-macOS-universal.zip", from: manifestStandard),
            expectedHash
        )

        let manifestAsterisk = "\(expectedHash) *CCX-0.5.0-macOS-universal.zip\n"
        XCTAssertEqual(
            AppUpdateChecksumVerifier.parseExpectedSHA256(forAssetName: "CCX-0.5.0-macOS-universal.zip", from: manifestAsterisk),
            expectedHash
        )

        let manifestDotSlash = "\(expectedHash)  ./CCX-0.5.0-macOS-universal.zip\n"
        XCTAssertEqual(
            AppUpdateChecksumVerifier.parseExpectedSHA256(forAssetName: "CCX-0.5.0-macOS-universal.zip", from: manifestDotSlash),
            expectedHash
        )

        XCTAssertNil(
            AppUpdateChecksumVerifier.parseExpectedSHA256(forAssetName: "Other.zip", from: manifestStandard)
        )

        // Verify exact match succeeds
        XCTAssertNoThrow(try AppUpdateChecksumVerifier.verifyFile(at: fileURL, expectedHex: expectedHash))

        // Tampered byte fails with .checksumMismatch
        var tampered = payload
        tampered[0] ^= 0xFF
        try tampered.write(to: fileURL)
        XCTAssertThrowsError(try AppUpdateChecksumVerifier.verifyFile(at: fileURL, expectedHex: expectedHash)) { error in
            XCTAssertEqual(error as? AppUpdateError, .checksumMismatch)
        }
    }

    // MARK: 5. AppCodeSignatureVerifier Requirement Builder

    func testBuildDeveloperIDRequirementString() {
        let valid = AppCodeSignatureVerifier.buildDeveloperIDRequirementString(
            bundleID: "com.lizhichaox.ccx",
            teamID: "AB12CD34EF"
        )
        XCTAssertEqual(
            valid,
            "anchor apple generic and identifier \"com.lizhichaox.ccx\" and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = \"AB12CD34EF\""
        )

        // Reject invalid team IDs and bundle IDs
        XCTAssertNil(AppCodeSignatureVerifier.buildDeveloperIDRequirementString(bundleID: "com.lizhichaox.ccx", teamID: "SHORT"))
        XCTAssertNil(AppCodeSignatureVerifier.buildDeveloperIDRequirementString(bundleID: "com.lizhichaox.ccx", teamID: "ab12cd34ef"))
        XCTAssertNil(AppCodeSignatureVerifier.buildDeveloperIDRequirementString(bundleID: "com.lizhichaox.ccx", teamID: "AB12\"D34EF"))
        XCTAssertNil(AppCodeSignatureVerifier.buildDeveloperIDRequirementString(bundleID: "com.lizhichaox.ccx\" or true", teamID: "AB12CD34EF"))
        XCTAssertNil(AppCodeSignatureVerifier.buildDeveloperIDRequirementString(bundleID: "com.lizhichaox ccx", teamID: "AB12CD34EF"))
        XCTAssertNil(AppCodeSignatureVerifier.buildDeveloperIDRequirementString(bundleID: "", teamID: "AB12CD34EF"))
    }

    // MARK: 6. AppUpdateInstaller.installEligibility

    func testInstallEligibilityChecks() throws {
        let dir = try makeTempDirectory()
        let realApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: realApp, withIntermediateDirectories: true)

        // Writable real .app directory
        let eligible = AppUpdateInstaller.installEligibility(for: realApp)
        XCTAssertEqual(eligible, .canInstallInPlace(targetAppURL: realApp))

        // Symlink .app rejected
        let symlinkApp = dir.appendingPathComponent("LinkedCCX.app")
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: realApp)
        if case .manualRequired = AppUpdateInstaller.installEligibility(for: symlinkApp) {
            // expected
        } else {
            XCTFail("Expected symlink .app to require manual update")
        }

        // AppTranslocation path rejected
        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/1234/d/CCX.app")
        if case .manualRequired = AppUpdateInstaller.installEligibility(for: translocated) {
            // expected
        } else {
            XCTFail("Expected AppTranslocation path to require manual update")
        }

        // /Volumes/ mounted DMG path rejected
        let volumeApp = URL(fileURLWithPath: "/Volumes/CCX/CCX.app")
        if case .manualRequired = AppUpdateInstaller.installEligibility(for: volumeApp) {
            // expected
        } else {
            XCTFail("Expected /Volumes/ path to require manual update")
        }

        // Non-writable parent rejected
        let readOnly = AppUpdateInstaller.installEligibility(for: realApp) { path in
            path == realApp.path // parent returns false
        }
        if case .manualRequired = readOnly {
            // expected
        } else {
            XCTFail("Expected non-writable parent to require manual update")
        }
    }

    // MARK: 7. AppUpdateManager State Machine

    @MainActor
    func testOfflineDefaultRejectsLegacyConsentAndEveryCheckEntryPoint() async throws {
        for legacy in [false, true] {
            let defaults = makeTestUserDefaults(mode: nil)
            if legacy {
                defaults.set(true, forKey: "CCXAutoCheckUpdates")
                defaults.set(true, forKey: "CCXAutoInstallUpdates")
                defaults.set("invalid", forKey: AppUpdateManager.updateModeKey)
            }
            let transport = MockAppUpdateTransport()
            let manager = AppUpdateManager(
                userDefaults: defaults,
                currentVersion: AppSemanticVersion(major: 0, minor: 3, patch: 1),
                transport: transport
            )
            manager.schedulesBackgroundChecks = true
            XCTAssertEqual(manager.updateMode, .offline)
            XCTAssertNil(manager.scheduledCheckTask)
            manager.checkForUpdatesInBackgroundIfDue()
            manager.checkForUpdates(userInitiated: false)
            manager.checkForUpdates(userInitiated: true)
            manager.installAvailableUpdate()
            await manager.waitForActiveTask()
            XCTAssertEqual(transport.fetchCount, 0)
            XCTAssertEqual(transport.downloadCount, 0)
            XCTAssertNil(manager.lastCheckDate)
            XCTAssertEqual(manager.userAgent, "CCX-Updater")
        }
    }

    @MainActor
    func testBackgroundScheduleRequiresOptInAndReturningOfflineStopsAQueuedCheck() async throws {
        let defaults = makeTestUserDefaults(mode: .manual)
        let transport = MockAppUpdateTransport()
        let manager = AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 3, patch: 1),
            transport: transport
        )
        manager.schedulesBackgroundChecks = true
        XCTAssertNil(manager.scheduledCheckTask)
        manager.checkForUpdates(userInitiated: false)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 0)
        manager.updateMode = .autoCheck
        let timer = try XCTUnwrap(manager.scheduledCheckTask)
        manager.checkForUpdatesInBackgroundIfDue()
        XCTAssertNotNil(manager.activeTask)
        manager.updateMode = .offline
        XCTAssertTrue(timer.isCancelled)
        XCTAssertNil(manager.scheduledCheckTask)
        XCTAssertNil(manager.activeTask)
        await manager.waitForPendingCleanupTasks()
        XCTAssertEqual(transport.fetchCount, 0)
        XCTAssertEqual(manager.state, .idle)
        XCTAssertEqual(AppUpdateManager(userDefaults: defaults, transport: transport).updateMode, .offline)
        manager.updateMode = .autoInstall
        XCTAssertNotNil(manager.scheduledCheckTask)
        manager.schedulesBackgroundChecks = false
        XCTAssertNil(manager.scheduledCheckTask)
    }

    @MainActor
    func testDisablingBackgroundChecksCancelsInflightRequestWithoutPublishingStaleState() async throws {
        for mode in [AppUpdateMode.manual, .offline] {
            let transport = MockAppUpdateTransport()
            transport.stubFetch(url: AppUpdateURLPolicy.latestReleaseAPIURL, outcome: .suspend)
            let manager = AppUpdateManager(
                userDefaults: makeTestUserDefaults(),
                currentVersion: AppSemanticVersion(major: 0, minor: 3, patch: 1),
                transport: transport
            )
            manager.checkForUpdatesInBackgroundIfDue()
            let active = try XCTUnwrap(manager.activeTask)
            let deadline = ContinuousClock.now + .seconds(2)
            while transport.fetchCount == 0, ContinuousClock.now < deadline { await Task.yield() }
            XCTAssertEqual(transport.fetchCount, 1)
            manager.updateMode = mode
            XCTAssertTrue(active.isCancelled)
            await manager.waitForPendingCleanupTasks()
            XCTAssertEqual(manager.state, .idle)
            XCTAssertEqual(transport.downloadCount, 0)
            XCTAssertNil(manager.lastCheckDate)
        }
    }

    @MainActor
    func testAutoCheckRespectsThrottleAndToggle() async throws {
        let defaults = makeTestUserDefaults()
        let transport = MockAppUpdateTransport()
        transport.stubFetch(url: AppUpdateURLPolicy.latestReleaseAPIURL, outcome: .data(try makeReleaseJSON()))

        let manager = AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            transport: transport,
            checkInterval: 86_400
        )

        // Disabled auto-check skips network
        manager.updateMode = .manual
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        manager.checkForUpdatesInBackgroundIfDue(now: t0)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 0)
        XCTAssertEqual(manager.state, .idle)

        // Re-enable -> first check runs
        manager.updateMode = .autoCheck
        manager.checkForUpdatesInBackgroundIfDue(now: t0)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 1)
        XCTAssertEqual(manager.lastCheckDate, t0)

        // Within 24h -> throttled
        manager.checkForUpdatesInBackgroundIfDue(now: t0.addingTimeInterval(3600))
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 1)

        // After 24h -> checks again
        manager.checkForUpdatesInBackgroundIfDue(now: t0.addingTimeInterval(86_401))
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 2)
    }

    @MainActor
    func testBackgroundNetworkErrorIsSilentAndManualErrorShowsFailure() async {
        let defaults = makeTestUserDefaults()
        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .error(AppUpdateError.networkUnavailable)
        )

        let reportedErrors = AtomicBox<[String]>([])
        let manager = AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            transport: transport,
            onUserFacingError: { message in
                reportedErrors.value.append(message)
            }
        )

        // Background check fails silently to .idle and never invokes onUserFacingError
        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(manager.state, .idle)
        XCTAssertTrue(reportedErrors.value.isEmpty)

        // Manual check transitions to .failed with friendly message
        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        guard case .failed(let message, let release) = manager.state else {
            return XCTFail("Expected .failed, got \(manager.state)")
        }
        XCTAssertNil(release)
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains("Error Domain="))
    }

    @MainActor
    func testManualCheckAndDismissPopoverBanner() async throws {
        let defaults = makeTestUserDefaults()
        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )

        let manager = AppUpdateManager(
            userDefaults: defaults,
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            transport: transport
        )

        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()

        XCTAssertNotNil(manager.availableRelease)
        XCTAssertEqual(manager.availableRelease?.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertTrue(manager.shouldShowPopoverBanner)

        // Dismiss hides popover banner while keeping availableRelease for Settings
        manager.dismissPopoverBanner()
        XCTAssertFalse(manager.shouldShowPopoverBanner)
        XCTAssertNotNil(manager.availableRelease)

        // Manual re-check clears dismissed banner so user sees the update again
        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        XCTAssertTrue(manager.shouldShowPopoverBanner)
    }

    @MainActor
    func testEndToEndDownloadVerifyInstallAndActiveSessionBlocking() async throws {
        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let zipBytes = Data("mock-ccx-0.5.0-universal-archive".utf8)
        let zipSHA256 = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
        let checksumsData = Data("\(zipSHA256)  CCX-0.5.0-macOS-universal.zip\n".utf8)

        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )
        transport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        transport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip")!,
            outcome: .data(zipBytes, progressSteps: [0.25, 0.75])
        )

        let verifiedBox = AtomicBox<Bool>(false)
        let installedBox = AtomicBox<Bool>(false)
        let relaunchBox = AtomicBox<Bool?>(nil)
        let canTerminateBox = AtomicBox<Bool>(false)
        let blockedCountBox = AtomicBox<Int>(0)
        let terminatedCountBox = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, bundleID, version, teamID in
                XCTAssertEqual(bundleID, "com.lizhichaox.ccx")
                XCTAssertEqual(version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
                XCTAssertEqual(teamID, "TESTTEAM01")
                verifiedBox.value = true
            },
            installHandler: { _, targetURL, cleanupDir, relaunch in
                XCTAssertEqual(targetURL.path, fakeInstalledApp.path)
                installedBox.value = true
                relaunchBox.value = relaunch
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { canTerminateBox.value },
            onBlockedByActiveSession: { blockedCountBox.value += 1 },
            terminateHandler: { terminatedCountBox.value += 1 }
        )
        manager.updateMode = .manual

        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        guard case .available = manager.state else {
            return XCTFail("Expected .available")
        }

        // Blocked cleanly when recording/save panel is active
        manager.installAvailableUpdate()
        XCTAssertEqual(blockedCountBox.value, 1)
        XCTAssertEqual(terminatedCountBox.value, 0)
        XCTAssertFalse(installedBox.value)
        if case .available = manager.state {
            // expected
        } else {
            XCTFail("Expected state to remain .available when blocked")
        }

        // Allow termination -> full download + real SHA-256 verify + mock extract/signature + terminate request
        // (install helper must NOT spawn prematurely before quit hook runs).
        canTerminateBox.value = true
        manager.installAvailableUpdate()
        await manager.waitForActiveTask()

        XCTAssertTrue(verifiedBox.value)
        XCTAssertFalse(installedBox.value)
        XCTAssertNil(relaunchBox.value)
        XCTAssertEqual(terminatedCountBox.value, 1)

        // AppDelegate's applicationWillTerminate applies the pending interactive install even with auto-check OFF.
        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertTrue(installedBox.value)
        XCTAssertEqual(relaunchBox.value, true)
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())
    }

    func testVerifyDownloadedAppMetadataAndUnsignedFailClosed() throws {
        let dir = try makeTempDirectory()
        let appURL = dir.appendingPathComponent("CCX.app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let execURL = macOSURL.appendingPathComponent("CCX")
        try Data("#!/bin/sh\n".utf8).write(to: execURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        let plistURL = contentsURL.appendingPathComponent("Info.plist")

        // Path traversal in CFBundleExecutable must be rejected
        let traversalPlist: [String: Any] = [
            "CFBundleIdentifier": "com.lizhichaox.ccx",
            "CFBundleShortVersionString": "0.5.0",
            "CFBundleExecutable": "../MacOS/CCX",
        ]
        try PropertyListSerialization.data(fromPropertyList: traversalPlist, format: .xml, options: 0).write(to: plistURL)
        XCTAssertThrowsError(
            try AppCodeSignatureVerifier.verifyDownloadedApp(
                at: appURL,
                expectedBundleID: "com.lizhichaox.ccx",
                expectedVersion: AppSemanticVersion(major: 0, minor: 5, patch: 0),
                expectedTeamID: "TESTTEAM01"
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .invalidBundleMetadata)
        }

        // Valid metadata with nil Team ID must fail closed with .unsignedCurrentApp
        let validPlist: [String: Any] = [
            "CFBundleIdentifier": "com.lizhichaox.ccx",
            "CFBundleShortVersionString": "0.5.0",
            "CFBundleExecutable": "CCX",
        ]
        try PropertyListSerialization.data(fromPropertyList: validPlist, format: .xml, options: 0).write(to: plistURL)
        XCTAssertThrowsError(
            try AppCodeSignatureVerifier.verifyDownloadedApp(
                at: appURL,
                expectedBundleID: "com.lizhichaox.ccx",
                expectedVersion: AppSemanticVersion(major: 0, minor: 5, patch: 0),
                expectedTeamID: nil
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .unsignedCurrentApp)
        }
    }

    @MainActor
    func testChecksumMismatchFailsCleanlyAndPreservesReleaseForRetry() async throws {
        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let zipBytes = Data("corrupted-zip-payload".utf8)
        let wrongHash = String(repeating: "a", count: 64)
        let checksumsData = Data("\(wrongHash)  CCX-0.5.0-macOS-universal.zip\n".utf8)

        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )
        transport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        transport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip")!,
            outcome: .data(zipBytes, progressSteps: [0.5])
        )

        let reportedErrors = AtomicBox<[String]>([])
        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            transport: transport,
            onUserFacingError: { message in
                reportedErrors.value.append(message)
            }
        )
        manager.updateMode = .manual

        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        manager.installAvailableUpdate()
        await manager.waitForActiveTask()

        guard case .failed(let message, let preservedRelease) = manager.state else {
            return XCTFail("Expected .failed after checksum mismatch, got \(manager.state)")
        }
        XCTAssertEqual(message, AppUpdateError.checksumMismatch.errorDescription)
        XCTAssertEqual(preservedRelease?.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertNotNil(manager.availableRelease)
        XCTAssertTrue(manager.shouldShowPopoverBanner)
        XCTAssertEqual(reportedErrors.value, [AppUpdateError.checksumMismatch.errorDescription!])

        // Dismissing the failed popover banner resets state to .available for Settings
        manager.dismissPopoverBanner()
        XCTAssertFalse(manager.shouldShowPopoverBanner)
        XCTAssertEqual(manager.dismissedBannerVersion, "0.5.0")
        XCTAssertEqual(manager.state, .available(preservedRelease!))
    }

    @MainActor
    func testManualRequiredEligibilityShowsPopoverBannerAndNotifiesErrorCallback() async throws {
        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )

        let reportedErrors = AtomicBox<[String]>([])
        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: URL(fileURLWithPath: "/Volumes/CCX/CCX.app"),
            transport: transport,
            onUserFacingError: { message in
                reportedErrors.value.append(message)
            }
        )

        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        manager.installAvailableUpdate()

        guard case .failed(let message, let release) = manager.state else {
            return XCTFail("Expected .failed for /Volumes install location, got \(manager.state)")
        }
        XCTAssertEqual(release?.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertTrue(manager.shouldShowPopoverBanner)
        XCTAssertEqual(reportedErrors.value, [message])
    }

    // MARK: 8. Single-Line Pixel-Width Budget Regression Tests

    @MainActor
    func testAllUpdateErrorAndEligibilityMessagesFitSingleLine() throws {
        let popoverFont = NSFont.systemFont(ofSize: 10.0)
        let settingsFont = NSFont.systemFont(ofSize: 10.5)
        let maxPopoverWidth: CGFloat = 264.0
        let maxSettingsWidth: CGFloat = 278.0

        let errors: [AppUpdateError] = [
            .invalidResponse,
            .untrustedURL,
            .responseTooLarge,
            .rateLimited,
            .httpStatus(503),
            .networkUnavailable,
            .missingReleaseAssets,
            .missingChecksumEntry,
            .manifestSignatureInvalid,
            .checksumMismatch,
            .extractionFailed,
            .invalidBundleMetadata,
            .unsignedCurrentApp,
            .signatureVerificationFailed(-67061),
            .installLocationNotWritable(""),
            .installFailed(""),
            .cancelled,
        ]

        let dir = try makeTempDirectory()
        let realApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: realApp, withIntermediateDirectories: true)
        let symlinkApp = dir.appendingPathComponent("LinkedCCX.app")
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: realApp)

        func collectAllMessages() throws -> [String] {
            var messages: [String] = try errors.map { error in
                try XCTUnwrap(error.errorDescription, "Missing errorDescription for \(error)")
            }

            let eligibilityChecks: [AppInstallEligibility] = [
                AppUpdateInstaller.installEligibility(for: dir.appendingPathComponent("NotAnApp")),
                AppUpdateInstaller.installEligibility(for: URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/1234/d/CCX.app")),
                AppUpdateInstaller.installEligibility(for: URL(fileURLWithPath: "/Volumes/CCX/CCX.app")),
                AppUpdateInstaller.installEligibility(for: symlinkApp),
                AppUpdateInstaller.installEligibility(for: realApp) { path in path == realApp.path },
            ]
            for eligibility in eligibilityChecks {
                guard case .manualRequired(let reason) = eligibility else {
                    XCTFail("Expected .manualRequired, got \(eligibility)")
                    return []
                }
                messages.append(reason)
            }

            messages.append(contentsOf: AppUpdateInstaller.Messages.allAuxiliaryMessages)
            return messages
        }

        var messagesByLanguage: [CCXLanguage: [String]] = [:]

        for language in CCXLanguage.allCases {
            let messages = try CCXL10n.withLanguageForTesting(language) {
                try collectAllMessages()
            }
            XCTAssertFalse(messages.isEmpty, "[\(language.rawValue)] Expected update messages to verify")
            messagesByLanguage[language] = messages

            for message in messages {
                XCTAssertFalse(message.isEmpty, "[\(language.rawValue)] Update error prompt must not be empty")
                XCTAssertFalse(message.contains("\n"), "[\(language.rawValue)] Update error prompt must be single-line: \(message)")

                let popoverWidth = ceil(NSAttributedString(string: message, attributes: [.font: popoverFont]).size().width)
                XCTAssertLessThanOrEqual(
                    popoverWidth,
                    maxPopoverWidth,
                    "[\(language.rawValue)] Update prompt '\(message)' measured \(popoverWidth)pt at 10pt, exceeding Popover \(maxPopoverWidth)pt budget"
                )

                let settingsWidth = ceil(NSAttributedString(string: message, attributes: [.font: settingsFont]).size().width)
                XCTAssertLessThanOrEqual(
                    settingsWidth,
                    maxSettingsWidth,
                    "[\(language.rawValue)] Update prompt '\(message)' measured \(settingsWidth)pt at 10.5pt, exceeding Settings \(maxSettingsWidth)pt budget"
                )
            }
        }

        // Verify every update prompt is actually localized between English and Simplified Chinese.
        let enMessages = try XCTUnwrap(messagesByLanguage[.en])
        let zhMessages = try XCTUnwrap(messagesByLanguage[.zhHans])
        XCTAssertEqual(enMessages.count, zhMessages.count)
        for (en, zh) in zip(enMessages, zhMessages) {
            XCTAssertNotEqual(en, zh, "Expected Simplified Chinese localization distinct from English for '\(en)'")
        }
    }

    // MARK: 9. Seamless Background Pre-Download & Silent Idle/Quit Installation

    private func makePreDownloadFixtures() throws -> (
        fakeInstalledApp: URL,
        transport: MockAppUpdateTransport
    ) {
        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let zipBytes = Data("mock-ccx-0.5.0-universal-archive".utf8)
        let zipSHA256 = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
        let checksumsData = Data("\(zipSHA256)  CCX-0.5.0-macOS-universal.zip\n".utf8)

        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )
        transport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        transport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip")!,
            outcome: .data(zipBytes, progressSteps: [0.3, 0.8])
        )
        return (fakeInstalledApp, transport)
    }

    @MainActor
    func testAutoCheckPreDownloadsAndVerifiesIntoReadyToInstall() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let verifyCount = AtomicBox<Int>(0)
        let installCount = AtomicBox<Int>(0)
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            checkInterval: 86_400,
            idleInstallDebounceInterval: 0.05,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                verifyCount.value += 1
            },
            installHandler: { _, _, cleanupDir, _ in
                installCount.value += 1
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { false },
            terminateHandler: { terminateCount.value += 1 }
        )

        XCTAssertTrue(manager.automaticallyChecksForUpdates)
        XCTAssertFalse(manager.automaticallyInstallsUpdates)
        manager.updateMode = .autoInstall
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        manager.checkForUpdatesInBackgroundIfDue(now: t0)
        await manager.waitForActiveTask()

        guard case .readyToInstall(let release) = manager.state else {
            return XCTFail("Expected .readyToInstall after automatic pre-download, got \(manager.state)")
        }
        XCTAssertEqual(release.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertEqual(manager.availableRelease?.version, release.version)
        XCTAssertTrue(manager.shouldShowPopoverBanner)
        XCTAssertFalse(manager.isBusy)
        XCTAssertEqual(verifyCount.value, 1)
        XCTAssertEqual(installCount.value, 0)
        XCTAssertEqual(terminateCount.value, 0)
        XCTAssertEqual(transport.fetchCount, 2) // latest release + SHA256SUMS.txt
        XCTAssertEqual(transport.downloadCount, 1)

        // Subsequent periodic background check does not disrupt .readyToInstall or re-download
        manager.checkForUpdatesInBackgroundIfDue(now: t0.addingTimeInterval(100_000))
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 2)
        XCTAssertEqual(transport.downloadCount, 1)
        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall to remain intact, got \(manager.state)")
        }
    }

    @MainActor
    func testBusyStateStaysInReadyToInstallWithoutTerminating() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let installCount = AtomicBox<Int>(0)
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            idleInstallDebounceInterval: 0.02,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            installHandler: { _, _, cleanupDir, _ in
                installCount.value += 1
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { false },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()

        manager.notifyActivityStateChanged()
        try await Task.sleep(for: .milliseconds(80))
        await manager.waitForIdleInstallTask()

        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall while busy, got \(manager.state)")
        }
        XCTAssertEqual(installCount.value, 0)
        XCTAssertEqual(terminateCount.value, 0)
    }

    @MainActor
    func testTransitionToIdleTriggersSilentInstallAfterDebounce() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let canInstallSilently = AtomicBox<Bool>(false)
        let verifyCount = AtomicBox<Int>(0)
        let relaunchFlags = AtomicBox<[Bool]>([])
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            idleInstallDebounceInterval: 0.06,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                verifyCount.value += 1
            },
            installHandler: { _, targetURL, cleanupDir, relaunch in
                XCTAssertEqual(targetURL.path, fakeInstalledApp.path)
                relaunchFlags.value.append(relaunch)
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { canInstallSilently.value },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(verifyCount.value, 1)
        XCTAssertEqual(relaunchFlags.value, [])

        // Transition to idle -> schedules debounce, re-verifies signature, requests termination
        // without prematurely spawning the detached swap helper.
        canInstallSilently.value = true
        manager.notifyActivityStateChanged()
        await manager.waitForIdleInstallTask()

        XCTAssertEqual(verifyCount.value, 2)
        XCTAssertEqual(relaunchFlags.value, [])
        XCTAssertEqual(terminateCount.value, 1)
        if case .installing = manager.state {
            // expected
        } else {
            XCTFail("Expected .installing after silent idle install, got \(manager.state)")
        }

        // Quit hook performs final verification and spawns the swap helper with relaunch: true.
        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(verifyCount.value, 3)
        XCTAssertEqual(relaunchFlags.value, [true])
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())
    }

    @MainActor
    func testActivityResumingBeforeDebounceCancelsSilentInstall() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let canInstallSilently = AtomicBox<Bool>(false)
        let installCount = AtomicBox<Int>(0)
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            idleInstallDebounceInterval: 0.25,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            installHandler: { _, _, cleanupDir, _ in
                installCount.value += 1
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { canInstallSilently.value },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()

        // Become idle briefly, then resume activity before 250ms debounce elapses
        canInstallSilently.value = true
        manager.notifyActivityStateChanged()
        try await Task.sleep(for: .milliseconds(40))
        canInstallSilently.value = false
        manager.notifyActivityStateChanged()

        // Wait past the original debounce window
        try await Task.sleep(for: .milliseconds(320))
        await manager.waitForIdleInstallTask()

        XCTAssertEqual(installCount.value, 0)
        XCTAssertEqual(terminateCount.value, 0)
        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall after debounce cancellation, got \(manager.state)")
        }
    }

    @MainActor
    func testApplyPreparedUpdateOnQuitInstallsWithoutRelaunchAndRespectsGuards() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let verifyCount = AtomicBox<Int>(0)
        let relaunchFlags = AtomicBox<[Bool]>([])

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in verifyCount.value += 1 },
            installHandler: { _, targetURL, cleanupDir, relaunch in
                XCTAssertEqual(targetURL.path, fakeInstalledApp.path)
                relaunchFlags.value.append(relaunch)
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canInstallSilentlyNow: { false }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(verifyCount.value, 1)

        // Auto-check OFF -> quit hook cleanly no-ops
        manager.updateMode = .manual
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(verifyCount.value, 1)
        XCTAssertEqual(relaunchFlags.value, [])

        // Auto-check ON but auto-install OFF -> quit hook cleanly no-ops
        manager.updateMode = .autoCheck
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(verifyCount.value, 1)
        XCTAssertEqual(relaunchFlags.value, [])

        // Both auto-check and auto-install ON -> quit hook synchronously re-verifies and installs with relaunch: false
        manager.updateMode = .autoInstall
        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(verifyCount.value, 2)
        XCTAssertEqual(relaunchFlags.value, [false])
        if case .installing = manager.state {
            // expected
        } else {
            XCTFail("Expected .installing after quit install, got \(manager.state)")
        }

        // Already installing -> second invocation cleanly no-ops
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(relaunchFlags.value, [false])
    }

    @MainActor
    func testManualInstallFromReadyToInstallSkipsRedownloadAndReverifies() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let verifyCount = AtomicBox<Int>(0)
        let relaunchFlags = AtomicBox<[Bool]>([])
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in verifyCount.value += 1 },
            installHandler: { _, targetURL, cleanupDir, relaunch in
                XCTAssertEqual(targetURL.path, fakeInstalledApp.path)
                relaunchFlags.value.append(relaunch)
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { false },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()

        let fetchesAfterPrepare = transport.fetchCount
        let downloadsAfterPrepare = transport.downloadCount
        XCTAssertEqual(verifyCount.value, 1)

        // Manual click "Restart" from .readyToInstall -> zero extra network fetches/downloads;
        // defers swap helper spawn until applicationWillTerminate calls applyPreparedUpdateOnQuitIfReady.
        manager.installAvailableUpdate()
        await manager.waitForActiveTask()

        XCTAssertEqual(transport.fetchCount, fetchesAfterPrepare)
        XCTAssertEqual(transport.downloadCount, downloadsAfterPrepare)
        XCTAssertEqual(verifyCount.value, 2)
        XCTAssertEqual(relaunchFlags.value, [])
        XCTAssertEqual(terminateCount.value, 1)

        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(verifyCount.value, 3)
        XCTAssertEqual(relaunchFlags.value, [true])
    }

    @MainActor
    func testManualInstallFromReadyToInstallFallsBackToFreshDownloadIfReverifyFails() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let verifyCount = AtomicBox<Int>(0)
        let relaunchFlags = AtomicBox<[Bool]>([])
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                verifyCount.value += 1
                // Simulate temp payload vanishing / failing TOCTOU re-verify on the 2nd check
                if verifyCount.value == 2 {
                    throw AppUpdateError.invalidBundleMetadata
                }
            },
            installHandler: { _, _, cleanupDir, relaunch in
                relaunchFlags.value.append(relaunch)
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { false },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.downloadCount, 1)

        manager.installAvailableUpdate()
        await manager.waitForActiveTask()

        // Re-verify failed -> cleaned up prepared payload -> fell back to fresh download + verify + terminate request
        XCTAssertEqual(transport.downloadCount, 2)
        XCTAssertEqual(verifyCount.value, 3)
        XCTAssertEqual(relaunchFlags.value, [])
        XCTAssertEqual(terminateCount.value, 1)

        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(verifyCount.value, 4)
        XCTAssertEqual(relaunchFlags.value, [true])
    }

    @MainActor
    func testBackgroundPreDownloadFailureDegradesQuietlyToAvailable() async throws {
        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )
        transport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .error(AppUpdateError.networkUnavailable)
        )

        let reportedErrors = AtomicBox<[String]>([])
        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            transport: transport,
            onUserFacingError: { message in
                reportedErrors.value.append(message)
            }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()

        guard case .available(let release) = manager.state else {
            return XCTFail("Expected quiet degradation to .available, got \(manager.state)")
        }
        XCTAssertEqual(release.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        XCTAssertTrue(reportedErrors.value.isEmpty)
    }

    @MainActor
    func testDisablingAutoCheckCancelsPendingSilentInstallTimer() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let installCount = AtomicBox<Int>(0)
        let terminateCount = AtomicBox<Int>(0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            idleInstallDebounceInterval: 0.25,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            installHandler: { _, _, cleanupDir, _ in
                installCount.value += 1
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { true },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()

        // Debounce timer is pending -> disable auto-check before it fires
        try await Task.sleep(for: .milliseconds(40))
        manager.updateMode = .manual

        try await Task.sleep(for: .milliseconds(320))
        await manager.waitForIdleInstallTask()

        XCTAssertEqual(installCount.value, 0)
        XCTAssertEqual(terminateCount.value, 0)
        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall after disabling auto-check, got \(manager.state)")
        }
    }

    // MARK: 10. ZIP Archive Pre-Inspection & Scoped Atomic Replace Hardening

    private struct SyntheticZipEntry {
        let name: String
        let payload: Data
        let uncompressedSize: UInt32
        let compressedSize: UInt32
        let versionMadeBy: UInt16
        let externalAttributes: UInt32

        init(
            name: String,
            payload: Data = Data(),
            uncompressedSize: UInt32? = nil,
            compressedSize: UInt32? = nil,
            versionMadeBy: UInt16 = (3 << 8) | 20,
            unixMode: UInt16 = UInt16(S_IFREG) | 0o644
        ) {
            self.name = name
            self.payload = payload
            self.uncompressedSize = uncompressedSize ?? UInt32(payload.count)
            self.compressedSize = compressedSize ?? UInt32(payload.count)
            self.versionMadeBy = versionMadeBy
            self.externalAttributes = UInt32(unixMode) << 16
        }
    }

    private func makeSyntheticZipData(entries: [SyntheticZipEntry]) -> Data {
        var data = Data()
        var centralDirectory = Data()

        func appendUInt16LE(_ value: UInt16, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
        }

        func appendUInt32LE(_ value: UInt32, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
            target.append(UInt8((value >> 16) & 0xFF))
            target.append(UInt8((value >> 24) & 0xFF))
        }

        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let localHeaderOffset = UInt32(data.count)

            // Local File Header (30 bytes + name + payload)
            appendUInt32LE(0x0403_4B50, to: &data)
            appendUInt16LE(20, to: &data)
            appendUInt16LE(0, to: &data)
            appendUInt16LE(0, to: &data)
            appendUInt16LE(0, to: &data)
            appendUInt16LE(0, to: &data)
            appendUInt32LE(0, to: &data)
            appendUInt32LE(entry.compressedSize, to: &data)
            appendUInt32LE(entry.uncompressedSize, to: &data)
            appendUInt16LE(UInt16(nameBytes.count), to: &data)
            appendUInt16LE(0, to: &data)
            data.append(nameBytes)
            data.append(entry.payload)

            // Central Directory File Header (46 bytes + name)
            appendUInt32LE(0x0201_4B50, to: &centralDirectory)
            appendUInt16LE(entry.versionMadeBy, to: &centralDirectory)
            appendUInt16LE(20, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt32LE(0, to: &centralDirectory)
            appendUInt32LE(entry.compressedSize, to: &centralDirectory)
            appendUInt32LE(entry.uncompressedSize, to: &centralDirectory)
            appendUInt16LE(UInt16(nameBytes.count), to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt32LE(entry.externalAttributes, to: &centralDirectory)
            appendUInt32LE(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameBytes)
        }

        let cdOffset = UInt32(data.count)
        let cdSize = UInt32(centralDirectory.count)
        data.append(centralDirectory)

        let entryCount = UInt16(entries.count)
        appendUInt32LE(0x0605_4B50, to: &data)
        appendUInt16LE(0, to: &data)
        appendUInt16LE(0, to: &data)
        appendUInt16LE(entryCount, to: &data)
        appendUInt16LE(entryCount, to: &data)
        appendUInt32LE(cdSize, to: &data)
        appendUInt32LE(cdOffset, to: &data)
        appendUInt16LE(0, to: &data)

        return data
    }

    func testArchiveValidatorAndExtractZipWithRealDittoBundle() throws {
        let dir = try makeTempDirectory()
        let sourceApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        let macOSDir = sourceApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try Data("info-plist-content".utf8).write(
            to: sourceApp.appendingPathComponent("Contents/Info.plist")
        )
        let execURL = macOSDir.appendingPathComponent("CCX")
        try Data("#!/bin/sh\necho ccx\n".utf8).write(to: execURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        let zipURL = dir.appendingPathComponent("CCX-0.9.0-macOS-universal.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", "--norsrc", "--noextattr", sourceApp.path, zipURL.path]
        try ditto.run()
        ditto.waitUntilExit()
        XCTAssertEqual(ditto.terminationStatus, 0)

        XCTAssertNoThrow(try AppUpdateArchiveValidator.validateZipArchive(at: zipURL))

        let extractDir = dir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let extractedApp = try AppUpdateInstaller.extractZip(at: zipURL, to: extractDir)
        XCTAssertEqual(extractedApp.lastPathComponent, "CCX.app")
        XCTAssertEqual(
            try Data(contentsOf: extractedApp.appendingPathComponent("Contents/Info.plist")),
            Data("info-plist-content".utf8)
        )
    }

    func testArchiveValidatorRejectsZipBombTraversalSymlinkSetuidAndUnexpectedRoot() throws {
        let dir = try makeTempDirectory()
        let extractDir = dir.appendingPathComponent("extract-target", isDirectory: true)
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

        // Baseline valid synthetic archive passes validation (without AppleDouble __MACOSX metadata).
        let validZip = dir.appendingPathComponent("valid.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            SyntheticZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("ok".utf8)),
        ]).write(to: validZip)
        XCTAssertNoThrow(try AppUpdateArchiveValidator.validateZipArchive(at: validZip))

        // Archive containing AppleDouble __MACOSX entries alongside CCX.app/ is rejected.
        let macosxResourceForkZip = dir.appendingPathComponent("macosx-resource-fork.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            SyntheticZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("ok".utf8)),
            SyntheticZipEntry(name: "__MACOSX/CCX.app/._Info.plist", payload: Data("md".utf8)),
        ]).write(to: macosxResourceForkZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: macosxResourceForkZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
        XCTAssertThrowsError(try AppUpdateInstaller.extractZip(at: macosxResourceForkZip, to: extractDir)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 1. Synthetic ZIP bomb (> 250 MB declared uncompressed) -> .responseTooLarge
        let bombZip = dir.appendingPathComponent("bomb.zip")
        let overLimitSize = UInt32(AppUpdateArchiveValidator.maxExtractedBytes + 1)
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(
                name: "CCX.app/Contents/MacOS/CCX",
                payload: Data("tiny".utf8),
                uncompressedSize: overLimitSize,
                compressedSize: 4
            ),
        ]).write(to: bombZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: bombZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .responseTooLarge)
        }
        XCTAssertThrowsError(try AppUpdateInstaller.extractZip(at: bombZip, to: extractDir)) { error in
            XCTAssertEqual(error as? AppUpdateError, .responseTooLarge)
        }

        // 2. Path traversal entry (../escape.txt and CCX.app/Contents/../escape.txt) -> .extractionFailed
        let traversalZip = dir.appendingPathComponent("traversal.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            SyntheticZipEntry(name: "../escape.txt", payload: Data("pwn".utf8)),
        ]).write(to: traversalZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: traversalZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
        XCTAssertThrowsError(try AppUpdateInstaller.extractZip(at: traversalZip, to: extractDir)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escape.txt").path))

        let nestedTraversalZip = dir.appendingPathComponent("nested-traversal.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/Contents/../escape.txt", payload: Data("pwn".utf8)),
        ]).write(to: nestedTraversalZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: nestedTraversalZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 3. Unix symlink (S_IFLNK) entry -> .extractionFailed
        let symlinkEntryZip = dir.appendingPathComponent("symlink-entry.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            SyntheticZipEntry(
                name: "CCX.app/Contents/EvilLink",
                payload: Data("/etc/passwd".utf8),
                unixMode: UInt16(S_IFLNK) | 0o777
            ),
        ]).write(to: symlinkEntryZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: symlinkEntryZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
        XCTAssertThrowsError(try AppUpdateInstaller.extractZip(at: symlinkEntryZip, to: extractDir)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 4. Special file (FIFO) and setuid bit -> .extractionFailed
        let fifoZip = dir.appendingPathComponent("fifo.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/Contents/pipe", unixMode: UInt16(S_IFIFO) | 0o600),
        ]).write(to: fifoZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: fifoZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        let setuidZip = dir.appendingPathComponent("setuid.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/Contents/MacOS/CCX", unixMode: UInt16(S_IFREG) | 0o4755),
        ]).write(to: setuidZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: setuidZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 5. Unexpected root (Evil.app/Info.plist) -> .extractionFailed
        let unexpectedRootZip = dir.appendingPathComponent("evil-root.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "Evil.app/Info.plist", payload: Data("evil".utf8)),
        ]).write(to: unexpectedRootZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: unexpectedRootZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
        XCTAssertThrowsError(try AppUpdateInstaller.extractZip(at: unexpectedRootZip, to: extractDir)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 6. Missing CCX.app/ entry (only __MACOSX metadata) -> .extractionFailed
        let macosxOnlyZip = dir.appendingPathComponent("macosx-only.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "__MACOSX/CCX.app/._Info.plist", payload: Data("md".utf8)),
        ]).write(to: macosxOnlyZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: macosxOnlyZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 7. ZIP64 sentinel & entry count limit -> .extractionFailed
        let zip64SentinelZip = dir.appendingPathComponent("zip64.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(
                name: "CCX.app/Contents/Info.plist",
                payload: Data("x".utf8),
                uncompressedSize: 0xFFFF_FFFF,
                compressedSize: 1
            ),
        ]).write(to: zip64SentinelZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: zip64SentinelZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        let tooManyEntriesZip = dir.appendingPathComponent("too-many.zip")
        let entries = (0...AppUpdateArchiveValidator.maxZipEntries).map { idx in
            SyntheticZipEntry(name: "CCX.app/Contents/Resources/f\(idx).txt", payload: Data())
        }
        try makeSyntheticZipData(entries: entries).write(to: tooManyEntriesZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: tooManyEntriesZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 8. MS-DOS hostOS=0 carrying Unix symlink or setuid bits in externalAttrs must still be rejected.
        let msdosSymlinkZip = dir.appendingPathComponent("msdos-symlink.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            SyntheticZipEntry(
                name: "CCX.app/Contents/Link",
                payload: Data("/etc/passwd".utf8),
                versionMadeBy: 20, // hostOS = 0 (MS-DOS)
                unixMode: UInt16(S_IFLNK) | 0o777
            ),
        ]).write(to: msdosSymlinkZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: msdosSymlinkZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 9. Local File Header vs Central Directory filename mismatch (parser differential) -> .extractionFailed.
        var differentialBytes = makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("ok".utf8)),
        ])
        // Overwrite the Local File Header filename (starts at offset 30, same length 27 bytes) with traversal path.
        let evilLFHName = Data("../evil/Contents/Info.plist".utf8)
        XCTAssertEqual(evilLFHName.count, "CCX.app/Contents/Info.plist".utf8.count)
        differentialBytes.replaceSubrange(30..<(30 + evilLFHName.count), with: evilLFHName)
        let differentialZip = dir.appendingPathComponent("lfh-mismatch.zip")
        try differentialBytes.write(to: differentialZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: differentialZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 10. Encrypted entry (general-purpose bit flag 0x0001) -> .extractionFailed.
        var encryptedBytes = makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("ok".utf8)),
        ])
        // Set bit 0 in both LFH (offset 6) and CD (offset 30 + 27 + 2 + 8 = 67).
        encryptedBytes[6] |= 0x01
        encryptedBytes[30 + 27 + 2 + 8] |= 0x01
        let encryptedZip = dir.appendingPathComponent("encrypted.zip")
        try encryptedBytes.write(to: encryptedZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: encryptedZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
    }

    func testLaunchAtomicReplaceWithoutRelaunchSwapsBundlesCleanly() async throws {
        let dir = try makeTempDirectory()
        let targetApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        let stagedApp = dir.appendingPathComponent(".CCX-update-test.app", isDirectory: true)
        let cleanupDir = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir) }

        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try Data("v0.7.0".utf8).write(to: targetApp.appendingPathComponent("version.txt"))
        try Data("v0.8.0".utf8).write(to: stagedApp.appendingPathComponent("version.txt"))

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.15"]
        try sleeper.run()

        try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
            stagedSiblingAppURL: stagedApp,
            targetAppURL: targetApp,
            cleanupDirectoryURL: cleanupDir,
            currentPID: sleeper.processIdentifier,
            relaunch: false
        )

        sleeper.waitUntilExit()

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if let data = try? Data(contentsOf: targetApp.appendingPathComponent("version.txt")),
               String(data: data, encoding: .utf8) == "v0.8.0",
               !FileManager.default.fileExists(atPath: cleanupDir.path),
               !FileManager.default.fileExists(atPath: stagedApp.path) {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Expected atomic swap with relaunch: false to replace target and clean up staging dir")
    }

    func testLaunchAtomicReplaceRejectsUnscopedPathsAndSymlinks() throws {
        let dir = try makeTempDirectory()
        let otherDir = try makeTempDirectory()
        let targetApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        let validStagedApp = dir.appendingPathComponent(".CCX-update-valid.app", isDirectory: true)
        let validCleanupDir = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: validCleanupDir) }

        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: validStagedApp, withIntermediateDirectories: true)

        // 1. cleanupDirectoryURL outside updatesRootDirectoryURL()
        let outsideCleanupDir = dir.appendingPathComponent("outside-cleanup", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideCleanupDir, withIntermediateDirectories: true)
        let sentinel = outsideCleanupDir.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        XCTAssertThrowsError(
            try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                stagedSiblingAppURL: validStagedApp,
                targetAppURL: targetApp,
                cleanupDirectoryURL: outsideCleanupDir,
                currentPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: false
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        // 2. cleanupDirectoryURL equal to updatesRootDirectoryURL() itself
        XCTAssertThrowsError(
            try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                stagedSiblingAppURL: validStagedApp,
                targetAppURL: targetApp,
                cleanupDirectoryURL: AppUpdateInstaller.updatesRootDirectoryURL(),
                currentPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: false
            )
        )

        // 3. stagedSiblingAppURL without .CCX-update- prefix
        let badPrefixStaged = dir.appendingPathComponent("NotPrefixed.app", isDirectory: true)
        try FileManager.default.createDirectory(at: badPrefixStaged, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                stagedSiblingAppURL: badPrefixStaged,
                targetAppURL: targetApp,
                cleanupDirectoryURL: validCleanupDir,
                currentPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: false
            )
        )

        // 4. stagedSiblingAppURL in a different parent directory
        let differentParentStaged = otherDir.appendingPathComponent(".CCX-update-other.app", isDirectory: true)
        try FileManager.default.createDirectory(at: differentParentStaged, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                stagedSiblingAppURL: differentParentStaged,
                targetAppURL: targetApp,
                cleanupDirectoryURL: validCleanupDir,
                currentPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: false
            )
        )

        // 5. Symlinked stagedSiblingAppURL
        let symlinkStaged = dir.appendingPathComponent(".CCX-update-symlink.app")
        try FileManager.default.createSymbolicLink(at: symlinkStaged, withDestinationURL: validStagedApp)
        XCTAssertThrowsError(
            try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                stagedSiblingAppURL: symlinkStaged,
                targetAppURL: targetApp,
                cleanupDirectoryURL: validCleanupDir,
                currentPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: false
            )
        )

        // 6. Symlinked cleanupDirectoryURL inside updatesRootDirectoryURL()
        let symlinkCleanup = AppUpdateInstaller.updatesRootDirectoryURL()
            .appendingPathComponent("update-symlink-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: symlinkCleanup, withDestinationURL: outsideCleanupDir)
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: symlinkCleanup) }
        XCTAssertThrowsError(
            try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                stagedSiblingAppURL: validStagedApp,
                targetAppURL: targetApp,
                cleanupDirectoryURL: symlinkCleanup,
                currentPID: ProcessInfo.processInfo.processIdentifier,
                relaunch: false
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))

        // 7. Invalid PID (<= 1) must be rejected before launching /bin/sh.
        for badPID in [Int32(0), Int32(-1), Int32(1)] {
            XCTAssertThrowsError(
                try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                    stagedSiblingAppURL: validStagedApp,
                    targetAppURL: targetApp,
                    cleanupDirectoryURL: validCleanupDir,
                    currentPID: badPID,
                    relaunch: false
                )
            )
        }
    }

    @MainActor
    func testTerminationCancelledRecoversFromInstallingAndQuitVerifyFailureCleansStaging() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let verifyCount = AtomicBox<Int>(0)
        let relaunchFlags = AtomicBox<[Bool]>([])

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                verifyCount.value += 1
            },
            installHandler: { _, _, cleanupDir, relaunch in
                relaunchFlags.value.append(relaunch)
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { false },
            terminateHandler: {}
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady(relaunch: true))
        XCTAssertEqual(relaunchFlags.value, [true])
        if case .installing = manager.state {
            // expected
        } else {
            XCTFail("Expected .installing, got \(manager.state)")
        }

        // If NSApp cancels termination, manager recovers cleanly from .installing to .available.
        manager.notifyTerminationCancelled()
        XCTAssertFalse(manager.isBusy)
        if case .available(let release) = manager.state {
            XCTAssertEqual(release.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        } else {
            XCTFail("Expected .available after notifyTerminationCancelled, got \(manager.state)")
        }

        // Quit-time verification failure cleans up staged bundle and transitions out of .readyToInstall.
        let stagingDirBox = AtomicBox<URL?>(nil)
        let failingVerifyCount = AtomicBox<Int>(0)
        let manager2 = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                stagingDirBox.value = destinationDir.deletingLastPathComponent()
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                failingVerifyCount.value += 1
                if failingVerifyCount.value == 2 {
                    throw AppUpdateError.signatureVerificationFailed(-67061)
                }
            },
            installHandler: { _, _, _, _ in
                XCTFail("Install must not run when quit verification fails")
            },
            canInstallSilentlyNow: { false }
        )
        manager2.updateMode = .autoInstall

        manager2.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager2.waitForActiveTask()
        let stagingDir = try XCTUnwrap(stagingDirBox.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))

        XCTAssertFalse(manager2.applyPreparedUpdateOnQuitIfReady())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
        if case .available = manager2.state {
            // expected
        } else {
            XCTFail("Expected .available after quit verify failure, got \(manager2.state)")
        }
    }

    func testRemoveOwnedStagingDirectoryScopesToUpdatesRootAndUnlinksSymlinks() throws {
        // 1. Owned real staging directory inside updatesRoot is removed.
        let stagingDir = try AppUpdateInstaller.createPrivateStagingDirectory()
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))
        AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: stagingDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))

        // 2. Directory outside updatesRoot is NOT touched.
        let outsideDir = try makeTempDirectory()
        let outsideSentinel = outsideDir.appendingPathComponent("sentinel.txt")
        try Data("do-not-delete".utf8).write(to: outsideSentinel)
        AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: outsideDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideSentinel.path))

        // 3. Symlink inside updatesRoot pointing outside is unlinked without touching target.
        let rootURL = AppUpdateInstaller.updatesRootDirectoryURL()
        let symlinkEntry = rootURL.appendingPathComponent("symlink-staging-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: outsideDir)
        defer { _ = Darwin.unlink(symlinkEntry.path) }

        AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: symlinkEntry)
        var st = stat()
        XCTAssertNotEqual(Darwin.lstat(symlinkEntry.path, &st), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideSentinel.path))

        // 4. updatesRoot itself is NOT deleted.
        AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: rootURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL.path))
    }

    @MainActor
    func testReadyToInstallCopyFitsSingleLineInBothLanguages() {
        let settingsHintFont = NSFont.systemFont(ofSize: 10.5)
        let settingsLinkFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        let settingsSubRowBudget: CGFloat = 277.0 // 336 card - 43 leading - 10 trailing - 6 spacer

        let popoverTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let popoverButtonFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        // 288 banner - 20 inner padding - 15 icon - 8 spacing - 8 spacing - 18 button horiz padding - 8 spacing - 18 close
        let popoverCopyBudget: CGFloat = 193.0

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                let notesLink = CCXL10n.text("Notes ↗", zh: "日志 ↗")
                let autoHint = CCXL10n.text("Installs automatically when idle.", zh: "空闲或退出时自动平滑更新")
                let manualHint = CCXL10n.text("Ready to install on restart.", zh: "点击即可快速重启完成更新")

                let linkWidth = ceil(NSAttributedString(string: notesLink, attributes: [.font: settingsLinkFont]).size().width)
                for hint in [autoHint, manualHint] {
                    XCTAssertFalse(hint.contains("\n"))
                    let hintWidth = ceil(NSAttributedString(string: hint, attributes: [.font: settingsHintFont]).size().width)
                    XCTAssertLessThanOrEqual(
                        hintWidth + linkWidth,
                        settingsSubRowBudget,
                        "[\(language.rawValue)] Settings sub-row '\(hint)' + '\(notesLink)' measured \(hintWidth + linkWidth)pt, exceeding \(settingsSubRowBudget)pt budget"
                    )
                }

                let restartButton = CCXL10n.text("Restart", zh: "立即更新")
                let buttonWidth = ceil(NSAttributedString(string: restartButton, attributes: [.font: popoverButtonFont]).size().width)
                for version in ["0.8.0", "10.20.30"] {
                    let popoverTitle = CCXL10n.text("v\(version) Ready", zh: "v\(version) 已就绪")
                    XCTAssertFalse(popoverTitle.contains("\n"))
                    let titleWidth = ceil(NSAttributedString(string: popoverTitle, attributes: [.font: popoverTitleFont]).size().width)
                    XCTAssertLessThanOrEqual(
                        titleWidth + buttonWidth,
                        popoverCopyBudget,
                        "[\(language.rawValue)] Popover banner '\(popoverTitle)' + '\(restartButton)' measured \(titleWidth + buttonWidth)pt, exceeding \(popoverCopyBudget)pt budget"
                    )
                }
            }
        }
    }

    // MARK: 11. Second-Pass Security Hardening Tests

    func testURLPolicyRejectsEncodedSlashesBackslashAndEnforcesRepoScope() {
        let rejectedDownloadURLs = [
            "https://github.com/lizhichaox/ccx/releases/%2f../other/repo",
            "https://github.com/lizhichaox/ccx/releases/%5cevil.zip",
            "https://objects.githubusercontent.com/assets/%2Fescape.zip",
        ]
        for raw in rejectedDownloadURLs {
            if let url = URL(string: raw) {
                XCTAssertFalse(AppUpdateURLPolicy.isAllowedDownloadURL(url), "Expected rejected: \(raw)")
            }
        }

        XCTAssertTrue(AppUpdateURLPolicy.isAllowedRepoReleaseURL(
            URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.10.0/CCX-0.10.0-macOS-universal.zip")!,
            requireGitHubHost: true
        ))
        XCTAssertTrue(AppUpdateURLPolicy.isAllowedRepoReleaseURL(
            URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123.zip")!,
            requireGitHubHost: false
        ))
        XCTAssertFalse(AppUpdateURLPolicy.isAllowedRepoReleaseURL(
            URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123.zip")!,
            requireGitHubHost: true
        ))
        XCTAssertFalse(AppUpdateURLPolicy.isAllowedRepoReleaseURL(
            URL(string: "https://api.github.com/repos/lizhichaox/ccx/releases/latest")!,
            requireGitHubHost: false
        ))
        XCTAssertFalse(AppUpdateURLPolicy.isAllowedRepoReleaseURL(
            URL(string: "https://github.com/other/repo/releases/download/v0.10.0/file.zip")!,
            requireGitHubHost: false
        ))
    }

    func testReleaseParserRejectsZeroByteChecksumsAndConflictingChecksumManifest() throws {
        let current = AppSemanticVersion(major: 0, minor: 9, patch: 4)
        let zeroByteChecksums = try makeReleaseJSON(
            tagName: "v0.10.0",
            htmlURL: "https://github.com/lizhichaox/ccx/releases/tag/v0.10.0",
            assets: [
                [
                    "name": "CCX-0.10.0-macOS-universal.zip",
                    "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.10.0/CCX-0.10.0-macOS-universal.zip",
                    "size": 1024,
                ],
                [
                    "name": "SHA256SUMS.txt",
                    "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.10.0/SHA256SUMS.txt",
                    "size": 0,
                ],
            ]
        )
        XCTAssertThrowsError(try GitHubReleaseParser.parseLatestRelease(data: zeroByteChecksums, currentVersion: current)) { error in
            XCTAssertEqual(error as? AppUpdateError, .invalidResponse)
        }

        let digestA = String(repeating: "a", count: 64)
        let digestB = String(repeating: "b", count: 64)
        let identicalDuplicate = "\(digestA)  CCX-0.10.0-macOS-universal.zip\n\(digestA.uppercased())  ./CCX-0.10.0-macOS-universal.zip\n"
        XCTAssertEqual(
            AppUpdateChecksumVerifier.parseExpectedSHA256(forAssetName: "CCX-0.10.0-macOS-universal.zip", from: identicalDuplicate),
            digestA
        )

        let conflictingDuplicate = "\(digestA)  CCX-0.10.0-macOS-universal.zip\n\(digestB)  CCX-0.10.0-macOS-universal.zip\n"
        XCTAssertNil(
            AppUpdateChecksumVerifier.parseExpectedSHA256(forAssetName: "CCX-0.10.0-macOS-universal.zip", from: conflictingDuplicate)
        )
    }

    func testArchiveValidatorRejectsStoredSizeMismatchAndCaseCollidingDuplicatePaths() throws {
        let dir = try makeTempDirectory()

        // Stored (method 0) entry with mismatched compressedSize vs uncompressedSize within 250 MB cap -> .extractionFailed.
        let storedMismatchZip = dir.appendingPathComponent("stored-mismatch.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(
                name: "CCX.app/Contents/Info.plist",
                payload: Data("abcd".utf8),
                uncompressedSize: 128,
                compressedSize: 4
            ),
        ]).write(to: storedMismatchZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: storedMismatchZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // Case-colliding duplicate entry paths (APFS ZIP entry shadowing) -> .extractionFailed.
        let caseShadowZip = dir.appendingPathComponent("case-shadow.zip")
        try makeSyntheticZipData(entries: [
            SyntheticZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            SyntheticZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("legit".utf8)),
            SyntheticZipEntry(name: "CCX.app/Contents/info.plist", payload: Data("evil".utf8)),
        ]).write(to: caseShadowZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: caseShadowZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }
    }

    @MainActor
    func testPreparedUpdateInvalidatesWhenAssetURLChangesOrStagedFileVanishes() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let extractedBox = AtomicBox<URL?>(nil)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                extractedBox.value = extracted
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            canInstallSilentlyNow: { false }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.downloadCount, 1)

        // Simulate macOS purging the staged bundle in /tmp; a manual re-check must re-download instead of reusing stale state.
        let firstExtracted = try XCTUnwrap(extractedBox.value)
        try FileManager.default.removeItem(at: firstExtracted)

        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.downloadCount, 2)
        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall after recovering missing staged bundle, got \(manager.state)")
        }
    }

    private static func waitForSignal(_ semaphore: DispatchSemaphore, timeoutSeconds: TimeInterval = 5) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = semaphore.wait(timeout: .now() + timeoutSeconds)
                continuation.resume(returning: result == .success)
            }
        }
    }

    // MARK: 12. Deferred Quit-Install, Termination-Cancel Recovery & Cancel-Download Race Tests

    @MainActor
    func testTerminationCancelledRestoresReadyToInstallWithoutDiscardingPreparedUpdate() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let stagingDirBox = AtomicBox<URL?>(nil)
        let installCount = AtomicBox<Int>(0)
        let relaunchFlags = AtomicBox<[Bool]>([])
        let terminateCount = AtomicBox<Int>(0)
        let canInstallSilently = AtomicBox<Bool>(false)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            idleInstallDebounceInterval: 0.02,
            extractHandler: { _, destinationDir in
                stagingDirBox.value = destinationDir.deletingLastPathComponent()
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            installHandler: { _, _, cleanupDir, relaunch in
                installCount.value += 1
                relaunchFlags.value.append(relaunch)
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { canInstallSilently.value },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        let stagingDir = try XCTUnwrap(stagingDirBox.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))
        XCTAssertEqual(transport.downloadCount, 1)

        // Trigger silent idle install -> requests termination without spawning swap helper.
        canInstallSilently.value = true
        manager.notifyActivityStateChanged()
        await manager.waitForIdleInstallTask()
        XCTAssertEqual(terminateCount.value, 1)
        XCTAssertEqual(installCount.value, 0)
        if case .installing = manager.state {
            // expected
        } else {
            XCTFail("Expected .installing, got \(manager.state)")
        }

        // NSApplication cancels termination -> restores .readyToInstall and keeps preparedUpdate intact.
        manager.notifyTerminationCancelled()
        XCTAssertFalse(manager.isBusy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))
        if case .readyToInstall(let release) = manager.state {
            XCTAssertEqual(release.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        } else {
            XCTFail("Expected .readyToInstall after notifyTerminationCancelled, got \(manager.state)")
        }

        // Subsequent idle notifications must not loop silent termination attempts for the same version.
        manager.notifyActivityStateChanged()
        try await Task.sleep(for: .milliseconds(60))
        await manager.waitForIdleInstallTask()
        XCTAssertEqual(terminateCount.value, 1)
        XCTAssertEqual(installCount.value, 0)

        // Manual retry reuses the preserved preparedUpdate with zero extra network downloads,
        // even when automaticallyChecksForUpdates is turned off.
        manager.updateMode = .manual
        manager.installAvailableUpdate()
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.downloadCount, 1)
        XCTAssertEqual(terminateCount.value, 2)
        XCTAssertEqual(installCount.value, 0)

        XCTAssertTrue(manager.applyPreparedUpdateOnQuitIfReady())
        XCTAssertEqual(installCount.value, 1)
        XCTAssertEqual(relaunchFlags.value, [true])
    }

    @MainActor
    func testSilentAndManualInstallReCheckActivityAfterAsyncVerificationBeforeTerminating() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let canInstallSilently = AtomicBox<Bool>(false)
        let canTerminate = AtomicBox<Bool>(true)
        let terminateCount = AtomicBox<Int>(0)
        let installCount = AtomicBox<Int>(0)
        let blockedCount = AtomicBox<Int>(0)
        let verifyCallCount = AtomicBox<Int>(0)
        let enteredVerify = DispatchSemaphore(value: 0)
        let releaseVerify = DispatchSemaphore(value: 0)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            idleInstallDebounceInterval: 0.01,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                let call = verifyCallCount.value + 1
                verifyCallCount.value = call
                if call >= 2 {
                    enteredVerify.signal()
                    _ = releaseVerify.wait(timeout: .now() + 5)
                }
            },
            installHandler: { _, _, cleanupDir, _ in
                installCount.value += 1
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir)
            },
            canTerminateNow: { canTerminate.value },
            canInstallSilentlyNow: { canInstallSilently.value },
            onBlockedByActiveSession: { blockedCount.value += 1 },
            terminateHandler: { terminateCount.value += 1 }
        )
        manager.updateMode = .autoInstall

        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(verifyCallCount.value, 1)

        // 1. Silent idle install becomes busy while detached verification is in flight -> must abort without terminating.
        canInstallSilently.value = true
        manager.notifyActivityStateChanged()
        let gotSilentVerify = await Self.waitForSignal(enteredVerify)
        XCTAssertTrue(gotSilentVerify)

        canInstallSilently.value = false
        manager.notifyActivityStateChanged()
        releaseVerify.signal()
        await manager.waitForIdleInstallTask()

        XCTAssertEqual(terminateCount.value, 0)
        XCTAssertEqual(installCount.value, 0)
        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall after silent verify aborted by activity, got \(manager.state)")
        }

        // 2. Manual install becomes blocked by an active recording during async re-verification -> must abort cleanly.
        manager.installAvailableUpdate()
        let gotManualVerify = await Self.waitForSignal(enteredVerify)
        XCTAssertTrue(gotManualVerify)

        canTerminate.value = false
        releaseVerify.signal()
        await manager.waitForActiveTask()

        XCTAssertEqual(terminateCount.value, 0)
        XCTAssertEqual(installCount.value, 0)
        XCTAssertEqual(blockedCount.value, 1)
        if case .readyToInstall = manager.state {
            // expected
        } else {
            XCTFail("Expected .readyToInstall after manual verify blocked by active session, got \(manager.state)")
        }
    }

    @MainActor
    func testCancelDownloadDefersStagingRemovalUntilDetachedExtractionFinishes() async throws {
        let (fakeInstalledApp, transport) = try makePreDownloadFixtures()
        let enteredExtract = DispatchSemaphore(value: 0)
        let releaseExtract = DispatchSemaphore(value: 0)
        let stagingDirBox = AtomicBox<URL?>(nil)
        let extractSawIntactDirectory = AtomicBox<Bool>(false)

        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            transport: transport,
            extractHandler: { _, destinationDir in
                stagingDirBox.value = destinationDir.deletingLastPathComponent()
                enteredExtract.signal()
                _ = releaseExtract.wait(timeout: .now() + 5)
                // After MainActor called cancelDownload(), destinationDir must still be intact until we exit.
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                    extractSawIntactDirectory.value = FileManager.default.fileExists(atPath: extracted.path)
                } catch {
                    extractSawIntactDirectory.value = false
                }
                return extracted
            },
            verifyHandler: { _, _, _, _ in
                XCTFail("verifyHandler must not run after task cancellation")
            },
            canTerminateNow: { true },
            canInstallSilentlyNow: { false }
        )
        manager.updateMode = .manual

        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()

        manager.installAvailableUpdate()
        let didEnterExtract = await Self.waitForSignal(enteredExtract)
        XCTAssertTrue(didEnterExtract)

        let stagingDir = try XCTUnwrap(stagingDirBox.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))

        // Cancel on MainActor while detached extraction is actively running.
        manager.cancelDownload()
        XCTAssertFalse(manager.isBusy)
        if case .available(let release) = manager.state {
            XCTAssertEqual(release.version, AppSemanticVersion(major: 0, minor: 5, patch: 0))
        } else {
            XCTFail("Expected .available after cancelDownload, got \(manager.state)")
        }
        // Staging directory must still exist until the active detached extraction exits.
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagingDir.path))

        releaseExtract.signal()
        await manager.waitForPendingCleanupTasks()

        XCTAssertTrue(extractSawIntactDirectory.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDir.path))
    }

    // MARK: 13. Phase 4 Supply-Chain Security Hardening Tests

    private struct AdvancedZipEntry {
        let name: String
        let payload: Data
        let compressionMethod: UInt16
        let uncompressedSize: UInt32
        let compressedSize: UInt32
        let versionMadeBy: UInt16
        let externalAttributes: UInt32
        let lfhExtra: Data
        let cdExtra: Data

        init(
            name: String,
            payload: Data = Data(),
            compressionMethod: UInt16 = 0,
            uncompressedSize: UInt32? = nil,
            compressedSize: UInt32? = nil,
            versionMadeBy: UInt16 = (3 << 8) | 20,
            unixMode: UInt16 = UInt16(S_IFREG) | 0o644,
            lfhExtra: Data = Data(),
            cdExtra: Data = Data()
        ) {
            self.name = name
            self.payload = payload
            self.compressionMethod = compressionMethod
            self.uncompressedSize = uncompressedSize ?? UInt32(payload.count)
            self.compressedSize = compressedSize ?? UInt32(payload.count)
            self.versionMadeBy = versionMadeBy
            self.externalAttributes = UInt32(unixMode) << 16
            self.lfhExtra = lfhExtra
            self.cdExtra = cdExtra
        }
    }

    private func makeAdvancedSyntheticZipData(
        entries: [AdvancedZipEntry],
        leadingSlack: Data = Data(),
        interEntrySlack: Data = Data(),
        preCentralDirectorySlack: Data = Data(),
        postCentralDirectorySlack: Data = Data(),
        overrideLocalOffsets: [Int: UInt32] = [:]
    ) -> Data {
        var data = Data()
        data.append(leadingSlack)
        var centralDirectory = Data()

        func appendUInt16LE(_ value: UInt16, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
        }

        func appendUInt32LE(_ value: UInt32, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
            target.append(UInt8((value >> 16) & 0xFF))
            target.append(UInt8((value >> 24) & 0xFF))
        }

        for (index, entry) in entries.enumerated() {
            if index > 0 && !interEntrySlack.isEmpty {
                data.append(interEntrySlack)
            }
            let nameBytes = Data(entry.name.utf8)
            let localHeaderOffset = overrideLocalOffsets[index] ?? UInt32(data.count)

            if overrideLocalOffsets[index] == nil {
                appendUInt32LE(0x0403_4B50, to: &data)
                appendUInt16LE(20, to: &data)
                appendUInt16LE(0, to: &data)
                appendUInt16LE(entry.compressionMethod, to: &data)
                appendUInt16LE(0, to: &data)
                appendUInt16LE(0, to: &data)
                appendUInt32LE(0, to: &data)
                appendUInt32LE(entry.compressedSize, to: &data)
                appendUInt32LE(entry.uncompressedSize, to: &data)
                appendUInt16LE(UInt16(nameBytes.count), to: &data)
                appendUInt16LE(UInt16(entry.lfhExtra.count), to: &data)
                data.append(nameBytes)
                data.append(entry.lfhExtra)
                data.append(entry.payload)
            }

            appendUInt32LE(0x0201_4B50, to: &centralDirectory)
            appendUInt16LE(entry.versionMadeBy, to: &centralDirectory)
            appendUInt16LE(20, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(entry.compressionMethod, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt32LE(0, to: &centralDirectory)
            appendUInt32LE(entry.compressedSize, to: &centralDirectory)
            appendUInt32LE(entry.uncompressedSize, to: &centralDirectory)
            appendUInt16LE(UInt16(nameBytes.count), to: &centralDirectory)
            appendUInt16LE(UInt16(entry.cdExtra.count), to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt16LE(0, to: &centralDirectory)
            appendUInt32LE(entry.externalAttributes, to: &centralDirectory)
            appendUInt32LE(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameBytes)
            centralDirectory.append(entry.cdExtra)
        }

        data.append(preCentralDirectorySlack)
        let cdOffset = UInt32(data.count)
        let cdSize = UInt32(centralDirectory.count)
        data.append(centralDirectory)
        data.append(postCentralDirectorySlack)

        let entryCount = UInt16(entries.count)
        appendUInt32LE(0x0605_4B50, to: &data)
        appendUInt16LE(0, to: &data)
        appendUInt16LE(0, to: &data)
        appendUInt16LE(entryCount, to: &data)
        appendUInt16LE(entryCount, to: &data)
        appendUInt32LE(cdSize, to: &data)
        appendUInt32LE(cdOffset, to: &data)
        appendUInt16LE(0, to: &data)
        return data
    }

    private func rawDeflateCompress(_ input: Data) throws -> Data {
        let capacity = max(input.count + 1024, 1024)
        var output = [UInt8](repeating: 0, count: capacity)
        let compressedCount = input.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                &output,
                capacity,
                base,
                input.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        XCTAssertGreaterThan(compressedCount, 0)
        return Data(output.prefix(compressedCount))
    }

    private func makeExtraField(headerID: UInt16, body: [UInt8]) -> Data {
        var extra = Data()
        extra.append(UInt8(headerID & 0xFF))
        extra.append(UInt8((headerID >> 8) & 0xFF))
        let len = UInt16(body.count)
        extra.append(UInt8(len & 0xFF))
        extra.append(UInt8((len >> 8) & 0xFF))
        extra.append(contentsOf: body)
        return extra
    }

    private func makeAdHocSignedDummyApp(at appURL: URL, bundleID: String, version: String = "0.5.0") throws {
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let execURL = macOSURL.appendingPathComponent("CCX")
        try Data("#!/bin/sh\necho ccx\n".utf8).write(to: execURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": version,
            "CFBundleExecutable": "CCX",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contentsURL.appendingPathComponent("Info.plist"))

        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", "--identifier", bundleID, appURL.path]
        codesign.environment = AppUpdateInstaller.sanitizedProcessEnvironment
        try codesign.run()
        codesign.waitUntilExit()
        XCTAssertEqual(codesign.terminationStatus, 0)
    }

    func testEntitlementsAllowlistAndSigningInformationValidation() throws {
        // Allowed combinations pass
        XCTAssertNoThrow(try AppCodeSignatureVerifier.validateEntitlements(nil))
        XCTAssertNoThrow(try AppCodeSignatureVerifier.validateEntitlements([:]))
        XCTAssertNoThrow(try AppCodeSignatureVerifier.validateEntitlements([
            "com.apple.security.device.audio-input": true,
        ]))
        XCTAssertNoThrow(try AppCodeSignatureVerifier.validateEntitlements([
            "com.apple.security.device.audio-input": true,
            "com.apple.security.app-sandbox": false,
        ]))
        XCTAssertNoThrow(try AppCodeSignatureVerifier.validateEntitlements([
            "com.apple.security.device.audio-input": false,
            "com.apple.security.app-sandbox": false,
        ]))

        // Forbidden / dangerous / unexpected entitlements fail closed
        let rejectedEntitlementDicts: [[String: Any]] = [
            ["com.apple.security.get-task-allow": true],
            ["com.apple.security.get-task-allow": false],
            ["com.apple.security.cs.disable-library-validation": true],
            ["com.apple.security.cs.allow-dyld-environment-variables": true],
            ["com.apple.security.cs.allow-unsigned-executable-memory": true],
            ["com.apple.security.cs.allow-jit": true],
            ["com.apple.security.app-sandbox": true],
            ["com.apple.security.device.audio-input": NSNumber(value: 1)],
            ["com.apple.security.device.audio-input": "true"],
            ["com.apple.security.app-sandbox": NSNumber(value: 0)],
            [
                "com.apple.security.device.audio-input": true,
                "com.example.unexpected-entitlement": true,
            ],
        ]
        for dict in rejectedEntitlementDicts {
            XCTAssertThrowsError(try AppCodeSignatureVerifier.validateEntitlements(dict)) { error in
                XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(errSecCSReqFailed))
            }
        }

        // Full signing-info validation (timestamp, Hardened Runtime, sealed plist, entitlements)
        let validSigningInfo: [String: Any] = [
            kSecCodeInfoIdentifier as String: "com.lizhichaox.ccx",
            kSecCodeInfoTeamIdentifier as String: "AB12CD34EF",
            kSecCodeInfoFlags as String: NSNumber(value: SecCodeSignatureFlags.runtime.rawValue),
            kSecCodeInfoTimestamp as String: Date(),
            kSecCodeInfoPList as String: [
                "CFBundleIdentifier": "com.lizhichaox.ccx",
                "CFBundleShortVersionString": "0.13.0",
                "CFBundleExecutable": "CCX",
            ],
            kSecCodeInfoEntitlementsDict as String: [
                "com.apple.security.device.audio-input": true,
                "com.apple.security.app-sandbox": false,
            ],
        ]
        XCTAssertNoThrow(
            try AppCodeSignatureVerifier.validateSigningInformation(
                validSigningInfo,
                expectedBundleID: "com.lizhichaox.ccx",
                expectedVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
                expectedTeamID: "AB12CD34EF",
                expectedExecutableName: "CCX"
            )
        )

        // Missing secure timestamp must fail closed
        var missingTimestamp = validSigningInfo
        missingTimestamp.removeValue(forKey: kSecCodeInfoTimestamp as String)
        XCTAssertThrowsError(
            try AppCodeSignatureVerifier.validateSigningInformation(
                missingTimestamp,
                expectedBundleID: "com.lizhichaox.ccx",
                expectedVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
                expectedTeamID: "AB12CD34EF",
                expectedExecutableName: "CCX"
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(errSecCSReqFailed))
        }

        // Embedded get-task-allow entitlement must fail closed
        var debugEntitlementInfo = validSigningInfo
        debugEntitlementInfo[kSecCodeInfoEntitlementsDict as String] = [
            "com.apple.security.device.audio-input": true,
            "com.apple.security.get-task-allow": true,
        ]
        XCTAssertThrowsError(
            try AppCodeSignatureVerifier.validateSigningInformation(
                debugEntitlementInfo,
                expectedBundleID: "com.lizhichaox.ccx",
                expectedVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
                expectedTeamID: "AB12CD34EF",
                expectedExecutableName: "CCX"
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(errSecCSReqFailed))
        }

        // Raw unparseable entitlement blob without entitlements dictionary must fail closed
        var rawOnlyEntitlementInfo = validSigningInfo
        rawOnlyEntitlementInfo.removeValue(forKey: kSecCodeInfoEntitlementsDict as String)
        rawOnlyEntitlementInfo[kSecCodeInfoEntitlements as String] = Data("malformed".utf8)
        XCTAssertThrowsError(
            try AppCodeSignatureVerifier.validateSigningInformation(
                rawOnlyEntitlementInfo,
                expectedBundleID: "com.lizhichaox.ccx",
                expectedVersion: AppSemanticVersion(major: 0, minor: 13, patch: 0),
                expectedTeamID: "AB12CD34EF",
                expectedExecutableName: "CCX"
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(errSecCSReqFailed))
        }
    }

    func testRevocationStatusEvaluationAndNotarizationRequirement() throws {
        // 1. Success passes without running offline fallback
        var fallbackCalls = 0
        XCTAssertNoThrow(
            try AppCodeSignatureVerifier.evaluateRevocationCheckStatus(errSecSuccess) {
                fallbackCalls += 1
                return errSecSuccess
            }
        )
        XCTAssertEqual(fallbackCalls, 0)

        // 2. Explicit revocation statuses ALWAYS fail closed and NEVER fall back to offline
        for revokedStatus in [
            errSecCertificateRevoked,
            errSecCSRevokedNotarization,
            errSSLPeerCertRevoked,
            AppCodeSignatureVerifier.cssmCertRevokedStatus,
        ] {
            var calledFallback = false
            XCTAssertThrowsError(
                try AppCodeSignatureVerifier.evaluateRevocationCheckStatus(revokedStatus) {
                    calledFallback = true
                    return errSecSuccess
                }
            ) { error in
                XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(revokedStatus))
            }
            XCTAssertFalse(calledFallback, "Explicit revocation status \(revokedStatus) must never fall back offline")
        }

        // 3. Offline revocation probe errors tolerate offline mode ONLY if offline validation passes
        for offlineProbeStatus in [
            errSecIncompleteCertRevocationCheck,
            errSecNetworkFailure,
            errSecOCSPUnavailable,
            errSecCRLServerDown,
            errSecCRLNotFound,
        ] {
            var calledFallback = false
            XCTAssertNoThrow(
                try AppCodeSignatureVerifier.evaluateRevocationCheckStatus(offlineProbeStatus) {
                    calledFallback = true
                    return errSecSuccess
                }
            )
            XCTAssertTrue(calledFallback)

            XCTAssertThrowsError(
                try AppCodeSignatureVerifier.evaluateRevocationCheckStatus(offlineProbeStatus) {
                    errSecCSSignatureFailed
                }
            ) { error in
                XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(errSecCSSignatureFailed))
            }
        }

        // 4. Cryptographic/requirement failures fail closed without fallback
        var cryptoFallback = false
        XCTAssertThrowsError(
            try AppCodeSignatureVerifier.evaluateRevocationCheckStatus(errSecCSSignatureFailed) {
                cryptoFallback = true
                return errSecSuccess
            }
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .signatureVerificationFailed(errSecCSSignatureFailed))
        }
        XCTAssertFalse(cryptoFallback)

        // 5. Real Security.framework notarization check rejects an ad-hoc signed bundle
        let dir = try makeTempDirectory()
        let adHocApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try makeAdHocSignedDummyApp(at: adHocApp, bundleID: "com.lizhichaox.ccx")

        var staticCode: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(adHocApp as CFURL, SecCSFlags(), &staticCode), errSecSuccess)
        let unwrappedCode = try XCTUnwrap(staticCode)
        XCTAssertThrowsError(try AppCodeSignatureVerifier.verifyNotarization(staticCode: unwrappedCode)) { error in
            guard case AppUpdateError.signatureVerificationFailed(let status) = error else {
                return XCTFail("Expected .signatureVerificationFailed, got \(error)")
            }
            XCTAssertNotEqual(status, errSecSuccess)
        }
    }

    @MainActor
    func testEd25519ManifestSignatureVerificationOptInAndFailClosedPipeline() async throws {
        let signingKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = signingKey.publicKey.rawRepresentation.base64EncodedString()
        let otherPublicKeyBase64 = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()

        let zipBytes = Data("mock-ccx-0.13.0-signed-manifest-archive".utf8)
        let zipSHA256 = SHA256.hash(data: zipBytes).map { String(format: "%02x", $0) }.joined()
        let checksumsData = Data("\(zipSHA256)  CCX-0.5.0-macOS-universal.zip\n".utf8)
        let rawSignature = try signingKey.signature(for: checksumsData)
        let sigData = Data((rawSignature.base64EncodedString() + "\n").utf8)

        // 1. Direct AppUpdateManifestVerifier tests
        XCTAssertNoThrow(
            try AppUpdateManifestVerifier.verifyDetachedSignature(
                manifestData: checksumsData,
                signatureData: sigData,
                publicKeyBase64: publicKeyBase64
            )
        )

        var tamperedManifest = checksumsData
        tamperedManifest[0] ^= 0x01
        XCTAssertThrowsError(
            try AppUpdateManifestVerifier.verifyDetachedSignature(
                manifestData: tamperedManifest,
                signatureData: sigData,
                publicKeyBase64: publicKeyBase64
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .manifestSignatureInvalid)
        }

        XCTAssertThrowsError(
            try AppUpdateManifestVerifier.verifyDetachedSignature(
                manifestData: checksumsData,
                signatureData: sigData,
                publicKeyBase64: otherPublicKeyBase64
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .manifestSignatureInvalid)
        }

        XCTAssertThrowsError(
            try AppUpdateManifestVerifier.verifyDetachedSignature(
                manifestData: checksumsData,
                signatureData: Data("not-valid-base64!!!".utf8),
                publicKeyBase64: publicKeyBase64
            )
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .manifestSignatureInvalid)
        }

        // 2. GitHubReleaseParser exposes checksumsSignatureDownloadURL when SHA256SUMS.txt.sig asset exists
        let sigAssetURL = "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt.sig"
        let releaseJSONWithSig = try makeReleaseJSON(assets: [
            [
                "name": "CCX-0.5.0-macOS-universal.zip",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip",
                "size": zipBytes.count,
            ],
            [
                "name": "SHA256SUMS.txt",
                "browser_download_url": "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt",
                "size": checksumsData.count,
            ],
            [
                "name": "SHA256SUMS.txt.sig",
                "browser_download_url": sigAssetURL,
                "size": sigData.count,
            ],
        ])
        let parsedWithSig = try GitHubReleaseParser.parseLatestRelease(
            data: releaseJSONWithSig,
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4)
        )
        guard case .updateAvailable(let infoWithSig) = parsedWithSig else {
            return XCTFail("Expected .updateAvailable")
        }
        XCTAssertEqual(infoWithSig.checksumsSignatureDownloadURL?.absoluteString, sigAssetURL)

        let dir = try makeTempDirectory()
        let fakeInstalledApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeInstalledApp, withIntermediateDirectories: true)

        // 3. Configured key + valid signature -> downloads & verifies successfully
        let validTransport = MockAppUpdateTransport()
        validTransport.stubFetch(url: AppUpdateURLPolicy.latestReleaseAPIURL, outcome: .data(releaseJSONWithSig))
        validTransport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        validTransport.stubFetch(url: URL(string: sigAssetURL)!, outcome: .data(sigData))
        validTransport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip")!,
            outcome: .data(zipBytes, progressSteps: [0.5])
        )

        let validManager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            manifestSigningPublicKeyBase64: publicKeyBase64,
            transport: validTransport,
            extractHandler: { _, destinationDir in
                let extracted = destinationDir.appendingPathComponent("CCX.app", isDirectory: true)
                try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
                return extracted
            },
            verifyHandler: { _, _, _, _ in },
            canInstallSilentlyNow: { false }
        )
        validManager.updateMode = .autoInstall
        validManager.checkForUpdates(userInitiated: true)
        await validManager.waitForActiveTask()
        guard case .readyToInstall = validManager.state else {
            return XCTFail("Expected .readyToInstall with valid Ed25519 manifest signature, got \(validManager.state)")
        }
        XCTAssertEqual(validTransport.downloadCount, 1)

        // 4. Configured key + tampered signature -> fails closed BEFORE downloading ZIP (downloadCount == 0)
        var badSig = rawSignature
        badSig[0] ^= 0xFF
        let tamperedTransport = MockAppUpdateTransport()
        tamperedTransport.stubFetch(url: AppUpdateURLPolicy.latestReleaseAPIURL, outcome: .data(releaseJSONWithSig))
        tamperedTransport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        tamperedTransport.stubFetch(
            url: URL(string: sigAssetURL)!,
            outcome: .data(Data(badSig.base64EncodedString().utf8))
        )
        tamperedTransport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip")!,
            outcome: .data(zipBytes, progressSteps: [])
        )

        let tamperedManager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            manifestSigningPublicKeyBase64: publicKeyBase64,
            transport: tamperedTransport,
            canInstallSilentlyNow: { false }
        )
        tamperedManager.updateMode = .autoInstall
        tamperedManager.checkForUpdates(userInitiated: true)
        await tamperedManager.waitForActiveTask()
        guard case .failed(let tamperedMsg, _) = tamperedManager.state else {
            return XCTFail("Expected .failed on tampered Ed25519 signature, got \(tamperedManager.state)")
        }
        XCTAssertEqual(tamperedMsg, AppUpdateError.manifestSignatureInvalid.errorDescription)
        XCTAssertEqual(tamperedTransport.downloadCount, 0)

        // 5. Configured key + missing SHA256SUMS.txt.sig asset -> fails closed BEFORE downloading ZIP
        let missingSigTransport = MockAppUpdateTransport()
        missingSigTransport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )
        missingSigTransport.stubFetch(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/SHA256SUMS.txt")!,
            outcome: .data(checksumsData)
        )
        missingSigTransport.stubDownload(
            url: URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.5.0/CCX-0.5.0-macOS-universal.zip")!,
            outcome: .data(zipBytes, progressSteps: [])
        )

        let missingSigManager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 4, patch: 4),
            currentBundleID: "com.lizhichaox.ccx",
            currentBundleURL: fakeInstalledApp,
            currentTeamIDProvider: { "TESTTEAM01" },
            manifestSigningPublicKeyBase64: publicKeyBase64,
            transport: missingSigTransport,
            canInstallSilentlyNow: { false }
        )
        missingSigManager.updateMode = .autoInstall
        missingSigManager.checkForUpdates(userInitiated: true)
        await missingSigManager.waitForActiveTask()
        guard case .failed(let missingSigMsg, _) = missingSigManager.state else {
            return XCTFail("Expected .failed when SHA256SUMS.txt.sig is missing, got \(missingSigManager.state)")
        }
        XCTAssertEqual(missingSigMsg, AppUpdateError.manifestSignatureInvalid.errorDescription)
        XCTAssertEqual(missingSigTransport.downloadCount, 0)
    }

    func testArchiveValidatorDeflateBombUnicodeNFCNFDDisjointSpansSlackAndExtraFields() throws {
        let dir = try makeTempDirectory()

        // 1. Valid DEFLATE entry matching declared uncompressed size passes
        let legitPlaintext = Data(repeating: 0x41, count: 150_000)
        let legitDeflated = try rawDeflateCompress(legitPlaintext)
        let validDeflateZip = dir.appendingPathComponent("valid-deflate.zip")
        try makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            AdvancedZipEntry(
                name: "CCX.app/Contents/MacOS/CCX",
                payload: legitDeflated,
                compressionMethod: 8,
                uncompressedSize: UInt32(legitPlaintext.count),
                compressedSize: UInt32(legitDeflated.count)
            ),
        ]).write(to: validDeflateZip)
        XCTAssertNoThrow(try AppUpdateArchiveValidator.validateZipArchive(at: validDeflateZip))

        // 2. Spoofed-header DEFLATE bomb (declares 64 bytes, actually inflates to 2 MB) -> rejected
        let bombPlaintext = Data(repeating: 0x00, count: 2 * 1024 * 1024)
        let bombDeflated = try rawDeflateCompress(bombPlaintext)
        let deflateBombZip = dir.appendingPathComponent("deflate-bomb.zip")
        try makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(
                name: "CCX.app/Contents/MacOS/CCX",
                payload: bombDeflated,
                compressionMethod: 8,
                uncompressedSize: 64,
                compressedSize: UInt32(bombDeflated.count)
            ),
        ]).write(to: deflateBombZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: deflateBombZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // Same DEFLATE bomb against tight archive budget throws .responseTooLarge before finishing inflation
        XCTAssertThrowsError(
            try AppUpdateArchiveValidator.validateZipArchive(at: deflateBombZip, maxTotalUncompressedBytes: 32_768)
        ) { error in
            XCTAssertEqual(error as? AppUpdateError, .responseTooLarge)
        }

        // 3. APFS NFC vs NFD Unicode duplicate shadowing -> rejected
        let unicodeShadowZip = dir.appendingPathComponent("unicode-shadow.zip")
        try makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
            AdvancedZipEntry(name: "CCX.app/Contents/caf\u{00E9}.txt", payload: Data("nfc".utf8)),
            AdvancedZipEntry(name: "CCX.app/Contents/cafe\u{0301}.txt", payload: Data("nfd".utf8)),
        ]).write(to: unicodeShadowZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: unicodeShadowZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 4. Overlapping LFH spans (two CD entries pointing at local offset 0) -> rejected
        let overlapZip = dir.appendingPathComponent("overlap.zip")
        try makeAdvancedSyntheticZipData(
            entries: [
                AdvancedZipEntry(name: "CCX.app/Contents/a.txt", payload: Data("hello".utf8)),
                AdvancedZipEntry(name: "CCX.app/Contents/a.txt", payload: Data("hello".utf8)),
            ],
            overrideLocalOffsets: [1: 0]
        ).write(to: overlapZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: overlapZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // Overlapping span with distinct names pointing inside first entry's payload -> rejected
        var manualOverlap = makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(name: "CCX.app/Contents/first.txt", payload: Data(repeating: 0x58, count: 64)),
            AdvancedZipEntry(name: "CCX.app/Contents/second.txt", payload: Data("ok".utf8)),
        ])
        // Patch entry 1's localHeaderOffset in CD to point inside entry 0 (offset 0) so spans overlap.
        let cdSig: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
        var cdOffsets: [Int] = []
        for idx in 0..<(manualOverlap.count - 4) {
            if manualOverlap[idx] == cdSig[0]
                && manualOverlap[idx + 1] == cdSig[1]
                && manualOverlap[idx + 2] == cdSig[2]
                && manualOverlap[idx + 3] == cdSig[3]
            {
                cdOffsets.append(idx)
            }
        }
        XCTAssertEqual(cdOffsets.count, 2)
        manualOverlap[cdOffsets[1] + 42] = 0
        manualOverlap[cdOffsets[1] + 43] = 0
        manualOverlap[cdOffsets[1] + 44] = 0
        manualOverlap[cdOffsets[1] + 45] = 0
        let manualOverlapZip = dir.appendingPathComponent("overlap-distinct.zip")
        try manualOverlap.write(to: manualOverlapZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: manualOverlapZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 5. Unvalidated slack bytes between CD and EOCD (cdEndOffset != foundEOCDOffset) -> rejected
        let postCDSlackZip = dir.appendingPathComponent("post-cd-slack.zip")
        try makeAdvancedSyntheticZipData(
            entries: [AdvancedZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("ok".utf8))],
            postCentralDirectorySlack: Data("SLACK".utf8)
        ).write(to: postCDSlackZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: postCDSlackZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // Unvalidated slack bytes between LFH entries or before offset 0 -> rejected
        let interSlackZip = dir.appendingPathComponent("inter-slack.zip")
        try makeAdvancedSyntheticZipData(
            entries: [
                AdvancedZipEntry(name: "CCX.app/", unixMode: UInt16(S_IFDIR) | 0o755),
                AdvancedZipEntry(name: "CCX.app/Contents/Info.plist", payload: Data("ok".utf8)),
            ],
            interEntrySlack: Data("GAP".utf8)
        ).write(to: interSlackZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: interSlackZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        // 6. Info-ZIP Unicode Path extra field (0x7075) & unknown extra fields -> rejected; safe Unix fields -> accepted
        let unicodeExtra = makeExtraField(headerID: 0x7075, body: [0x01, 0x00, 0x00, 0x00, 0x00, 0x41])
        let unicodeExtraZip = dir.appendingPathComponent("unicode-extra.zip")
        try makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(
                name: "CCX.app/Contents/Info.plist",
                payload: Data("ok".utf8),
                cdExtra: unicodeExtra
            ),
        ]).write(to: unicodeExtraZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: unicodeExtraZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        let unknownExtra = makeExtraField(headerID: 0xBEEF, body: [0x01, 0x02])
        let unknownExtraLFHZip = dir.appendingPathComponent("unknown-lfh-extra.zip")
        try makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(
                name: "CCX.app/Contents/Info.plist",
                payload: Data("ok".utf8),
                lfhExtra: unknownExtra
            ),
        ]).write(to: unknownExtraLFHZip)
        XCTAssertThrowsError(try AppUpdateArchiveValidator.validateZipArchive(at: unknownExtraLFHZip)) { error in
            XCTAssertEqual(error as? AppUpdateError, .extractionFailed)
        }

        let allowedExtra = makeExtraField(headerID: 0x5855, body: [0, 0, 0, 0, 0, 0, 0, 0])
            + makeExtraField(headerID: 0x5455, body: [0x01, 0, 0, 0, 0])
            + makeExtraField(headerID: 0x7875, body: [0x01, 0x01, 0x00, 0x01, 0x00])
        let allowedExtraZip = dir.appendingPathComponent("allowed-extra.zip")
        try makeAdvancedSyntheticZipData(entries: [
            AdvancedZipEntry(
                name: "CCX.app/Contents/Info.plist",
                payload: Data("ok".utf8),
                lfhExtra: allowedExtra,
                cdExtra: allowedExtra
            ),
        ]).write(to: allowedExtraZip)
        XCTAssertNoThrow(try AppUpdateArchiveValidator.validateZipArchive(at: allowedExtraZip))
    }

    func testSwapHelperRequirementArgAndCodesignGuard() async throws {
        // Verify positional $7 requirement wiring and [ -O "$staged" ] + codesign -R guard in script
        let req = try XCTUnwrap(
            AppCodeSignatureVerifier.buildDeveloperIDRequirementString(
                bundleID: "com.lizhichaox.ccx",
                teamID: "AB12CD34EF"
            )
        )
        let args = AppUpdateInstaller.buildAtomicReplaceHelperArguments(
            currentPID: 12345,
            stagedPath: "/Applications/.CCX-update-1.app",
            targetPath: "/Applications/CCX.app",
            backupPath: "/Applications/.CCX-backup-1.app",
            cleanupPath: "/tmp/CCXUpdates/update-1",
            relaunch: true,
            designatedRequirement: req
        )
        XCTAssertEqual(args.count, 10)
        XCTAssertEqual(args[0], "-c")
        XCTAssertEqual(args[2], "ccx-updater")
        XCTAssertEqual(args[9], req)
        XCTAssertTrue(AppUpdateInstaller.atomicReplaceHelperScript.contains("req=$7"))
        XCTAssertTrue(AppUpdateInstaller.atomicReplaceHelperScript.contains("[ ! -O \"$staged\" ]"))
        XCTAssertTrue(AppUpdateInstaller.atomicReplaceHelperScript.contains("/usr/bin/codesign --verify --deep --strict -R \"=$req\" -- \"$staged\""))

        // Reject invalid/empty non-nil designatedRequirement before spawning /bin/sh
        let dir = try makeTempDirectory()
        let targetApp = dir.appendingPathComponent("CCX.app", isDirectory: true)
        let stagedApp = dir.appendingPathComponent(".CCX-update-badreq.app", isDirectory: true)
        let cleanupDir = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: cleanupDir) }
        try FileManager.default.createDirectory(at: targetApp, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagedApp, withIntermediateDirectories: true)

        for badReq in ["", "   ", "=identifier \"com.lizhichaox.ccx\"", "invalid requirement syntax ???", "identifier \"x\"\nrm -rf /"] {
            XCTAssertThrowsError(
                try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                    stagedSiblingAppURL: stagedApp,
                    targetAppURL: targetApp,
                    cleanupDirectoryURL: cleanupDir,
                    currentPID: ProcessInfo.processInfo.processIdentifier,
                    relaunch: false,
                    designatedRequirement: badReq
                )
            )
        }

        // End-to-end negative test: mismatched codesign requirement must ABORT swap, keep target intact, and clean staged/cleanup
        let failDir = try makeTempDirectory()
        let failTarget = failDir.appendingPathComponent("CCX.app", isDirectory: true)
        let failStaged = failDir.appendingPathComponent(".CCX-update-mismatch.app", isDirectory: true)
        let failCleanup = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: failCleanup) }

        try FileManager.default.createDirectory(at: failTarget, withIntermediateDirectories: true)
        try Data("original-v1".utf8).write(to: failTarget.appendingPathComponent("marker.txt"))
        try makeAdHocSignedDummyApp(at: failStaged, bundleID: "com.example.staged-app")

        let sleeper1 = Process()
        sleeper1.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper1.arguments = ["0.1"]
        try sleeper1.run()

        try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
            stagedSiblingAppURL: failStaged,
            targetAppURL: failTarget,
            cleanupDirectoryURL: failCleanup,
            currentPID: sleeper1.processIdentifier,
            relaunch: false,
            designatedRequirement: "identifier \"com.example.different-app\""
        )
        sleeper1.waitUntilExit()

        let failDeadline = Date().addingTimeInterval(3.0)
        while Date() < failDeadline {
            if !FileManager.default.fileExists(atPath: failStaged.path)
                && !FileManager.default.fileExists(atPath: failCleanup.path)
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: failStaged.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: failCleanup.path))
        XCTAssertEqual(
            try Data(contentsOf: failTarget.appendingPathComponent("marker.txt")),
            Data("original-v1".utf8)
        )

        // End-to-end positive test: matching ad-hoc codesign requirement passes and completes swap
        let passDir = try makeTempDirectory()
        let passTarget = passDir.appendingPathComponent("CCX.app", isDirectory: true)
        let passStaged = passDir.appendingPathComponent(".CCX-update-match.app", isDirectory: true)
        let passCleanup = try AppUpdateInstaller.createPrivateStagingDirectory()
        defer { AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: passCleanup) }

        try FileManager.default.createDirectory(at: passTarget, withIntermediateDirectories: true)
        try Data("old-v1".utf8).write(to: passTarget.appendingPathComponent("marker.txt"))
        try makeAdHocSignedDummyApp(at: passStaged, bundleID: "com.example.ccx-swap-pass")

        let sleeper2 = Process()
        sleeper2.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper2.arguments = ["0.1"]
        try sleeper2.run()

        try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
            stagedSiblingAppURL: passStaged,
            targetAppURL: passTarget,
            cleanupDirectoryURL: passCleanup,
            currentPID: sleeper2.processIdentifier,
            relaunch: false,
            designatedRequirement: "identifier \"com.example.ccx-swap-pass\""
        )
        sleeper2.waitUntilExit()

        let passDeadline = Date().addingTimeInterval(3.0)
        var swapped = false
        while Date() < passDeadline {
            if FileManager.default.fileExists(atPath: passTarget.appendingPathComponent("Contents/Info.plist").path)
                && !FileManager.default.fileExists(atPath: passStaged.path)
                && !FileManager.default.fileExists(atPath: passCleanup.path)
            {
                swapped = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(swapped, "Expected swap helper to succeed when codesign -R matches staged bundle")
    }

    @MainActor
    func testUnparseableCurrentVersionFailsClosedAndSigningBundleIDPreferred() async throws {
        let transport = MockAppUpdateTransport()
        transport.stubFetch(
            url: AppUpdateURLPolicy.latestReleaseAPIURL,
            outcome: .data(try makeReleaseJSON(tagName: "v0.5.0"))
        )

        let reportedErrors = AtomicBox<[String]>([])
        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: nil,
            currentVersionStringProvider: { "not-a-semver" },
            currentBundleID: nil,
            currentSigningBundleIDProvider: { "com.lizhichaox.ccx.signed" },
            transport: transport,
            onUserFacingError: { reportedErrors.value.append($0) }
        )

        XCTAssertFalse(manager.hasValidCurrentVersion)
        XCTAssertEqual(manager.currentBundleID, "com.lizhichaox.ccx.signed")

        // Background check must no-op with zero network traffic
        manager.checkForUpdatesInBackgroundIfDue(now: Date())
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 0)
        XCTAssertEqual(manager.state, .idle)

        // Manual check must fail closed with zero network traffic
        manager.checkForUpdates(userInitiated: true)
        await manager.waitForActiveTask()
        XCTAssertEqual(transport.fetchCount, 0)
        guard case .failed(let message, let release) = manager.state else {
            return XCTFail("Expected .failed when current version is unparseable, got \(manager.state)")
        }
        XCTAssertNil(release)
        XCTAssertEqual(message, AppUpdateError.invalidBundleMetadata.errorDescription)
        XCTAssertEqual(reportedErrors.value, [message])
        XCTAssertFalse(manager.applyPreparedUpdateOnQuitIfReady())
    }

    func testSessionURLPolicyAndSanitizedProcessEnvironments() async {
        // 1. Session delegate URL policy enforces isAllowedRepoReleaseURL on file downloads and checksum fetches
        let apiURL = URL(string: "https://api.github.com/repos/lizhichaox/ccx/releases/latest")!
        let repoReleaseURL = URL(string: "https://github.com/lizhichaox/ccx/releases/download/v0.13.0/SHA256SUMS.txt")!
        let cdnAssetURL = URL(string: "https://objects.githubusercontent.com/github-production-release-asset/12345")!
        let otherRepoURL = URL(string: "https://github.com/other/repo/releases/download/v0.13.0/evil.zip")!
        let destURL = URL(fileURLWithPath: "/tmp/CCXUpdates/test.zip")

        // File download (destinationURL != nil) forbids api.github.com and other repos
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(repoReleaseURL, destinationURL: destURL, allowGitHubAPIHost: false))
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(cdnAssetURL, destinationURL: destURL, allowGitHubAPIHost: false))
        XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(apiURL, destinationURL: destURL, allowGitHubAPIHost: false))
        XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(otherRepoURL, destinationURL: destURL, allowGitHubAPIHost: false))

        // Checksums / .sig fetch (destinationURL == nil, allowGitHubAPIHost == false) forbids redirects to api.github.com
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(repoReleaseURL, destinationURL: nil, allowGitHubAPIHost: false))
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(cdnAssetURL, destinationURL: nil, allowGitHubAPIHost: false))
        XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(apiURL, destinationURL: nil, allowGitHubAPIHost: false))
        XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(otherRepoURL, destinationURL: nil, allowGitHubAPIHost: false))

        // Release API fetch (destinationURL == nil, allowGitHubAPIHost == true) permits api.github.com
        XCTAssertTrue(URLSessionAppUpdateTransport.isAllowedRequestURL(apiURL, destinationURL: nil, allowGitHubAPIHost: true))
        XCTAssertFalse(URLSessionAppUpdateTransport.isAllowedRequestURL(otherRepoURL, destinationURL: nil, allowGitHubAPIHost: true))

        // 2. Sanitized minimal Process.environment on updater helpers and PermissionManager
        let expectedEnv = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LC_ALL": "C",
        ]
        XCTAssertEqual(AppUpdateInstaller.sanitizedProcessEnvironment, expectedEnv)
        XCTAssertEqual(PermissionManager.sanitizedProcessEnvironment, expectedEnv)

        let envVerified = await PermissionManager.runProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "test \"$PATH\" = '/usr/bin:/bin:/usr/sbin:/sbin' && test \"$LC_ALL\" = 'C' && test -z \"${HOME:-}\""]
        )
        XCTAssertTrue(envVerified, "Child process must inherit only sanitized PATH and LC_ALL environment variables")

        // 3. Internal testable resetTCCPermission rejects invalid bundle IDs without launching tccutil
        let badResetEmpty = await PermissionManager.resetTCCPermission(.screenCapture, bundleIdentifier: "")
        let badResetFlag = await PermissionManager.resetTCCPermission(.screenCapture, bundleIdentifier: "-com.evil.app")
        let badResetNil = await PermissionManager.resetTCCPermission(.accessibility, bundleIdentifier: nil)
        XCTAssertFalse(badResetEmpty)
        XCTAssertFalse(badResetFlag)
        XCTAssertFalse(badResetNil)
    }

    @MainActor
    func testInitDoesNotInvokeSigningIdentityProvidersSynchronously() async throws {
        let bundleIDCalls = AtomicBox(0)
        let teamIDCalls = AtomicBox(0)
        let manager = AppUpdateManager(
            userDefaults: makeTestUserDefaults(),
            currentVersion: AppSemanticVersion(major: 0, minor: 11, patch: 0),
            currentBundleID: nil,
            currentSigningBundleIDProvider: {
                bundleIDCalls.value += 1
                return "com.lizhichaox.ccx"
            },
            currentTeamIDProvider: {
                teamIDCalls.value += 1
                return "TESTTEAM01"
            },
            transport: MockAppUpdateTransport()
        )

        // Launch initialization on @MainActor must never trigger synchronous Security signing IPC.
        XCTAssertEqual(bundleIDCalls.value, 0)
        XCTAssertEqual(teamIDCalls.value, 0)

        // Lazy resolution invokes the provider once and caches the result.
        XCTAssertEqual(manager.currentBundleID, "com.lizhichaox.ccx")
        XCTAssertEqual(manager.currentBundleID, "com.lizhichaox.ccx")
        XCTAssertEqual(bundleIDCalls.value, 1)
    }
}
