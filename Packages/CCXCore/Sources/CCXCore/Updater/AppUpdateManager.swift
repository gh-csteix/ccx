import Combine
import Foundation
import os

/// Coordinates background and manual update checks, verified pre-downloads,
/// silent idle/quit installation, and zero-wait manual atomic restarts.
@MainActor
public final class AppUpdateManager: ObservableObject {
    public nonisolated static let updateModeKey = "CCXUpdateNetworkMode"
    public nonisolated static let manifestSigningPublicKeyInfoKey = "CCXManifestSigningPublicKey"
    public static let lastCheckDateKey = "CCXLastUpdateCheckDate"
    public static let dismissedBannerVersionKey = "CCXDismissedUpdateBannerVersion"

    public typealias ExtractZipHandler = @Sendable (
        _ zipURL: URL,
        _ destinationDir: URL
    ) throws -> URL

    public typealias VerifyDownloadedAppHandler = @Sendable (
        _ appURL: URL,
        _ expectedBundleID: String,
        _ expectedVersion: AppSemanticVersion,
        _ expectedTeamID: String?
    ) throws -> Void

    public typealias InstallPreparedAppHandler = @Sendable (
        _ verifiedAppURL: URL,
        _ targetAppURL: URL,
        _ cleanupDirectoryURL: URL,
        _ relaunch: Bool
    ) throws -> Void

    internal struct PreparedUpdate: Sendable {
        let release: AppReleaseInfo
        let verifiedAppURL: URL
        let stagingDirURL: URL
        let targetAppURL: URL
    }

    internal struct PendingInstallOnTerminate: Sendable {
        let release: AppReleaseInfo
        let targetAppURL: URL
        let relaunch: Bool
        let initiatedSilently: Bool
    }

    private struct LifecycleState: Sendable {
        var scheduledCheckTask: Task<Void, Never>?
        var activeTask: Task<Void, Never>?
        var idleInstallTask: Task<Void, Never>?
        var preparedUpdate: PreparedUpdate?
    }

    @Published public internal(set) var state: AppUpdateState = .idle
    /// A single explicit choice gates both network access and unattended installs.
    @Published public var updateMode: AppUpdateMode {
        didSet {
            guard updateMode != oldValue else { return }
            userDefaults.set(updateMode.rawValue, forKey: Self.updateModeKey)
            if updateMode == .offline {
                cancelDownload()
                clearPreparedUpdate()
                state = .idle
            } else if activeTask != nil, isBackgroundUpdateTask {
                switch state {
                case .checking where !automaticallyChecksForUpdates:
                    cancelDownload()
                case .downloading, .verifying:
                    if !automaticallyInstallsUpdates { cancelDownload() }
                default:
                    break
                }
            }
            syncBackgroundSchedule()
            handleAutoInstallPolicyChanged()
        }
    }
    public var automaticallyChecksForUpdates: Bool { updateMode.automaticallyChecks }
    public var automaticallyInstallsUpdates: Bool { updateMode == .autoInstall }
    public var schedulesBackgroundChecks = false {
        didSet { syncBackgroundSchedule() }
    }
    internal var scheduledCheckTask: Task<Void, Never>? {
        get { lifecycleState.withLock(\.scheduledCheckTask) }
        set { lifecycleState.withLock { $0.scheduledCheckTask = newValue } }
    }
    @Published public internal(set) var lastCheckDate: Date?
    @Published public internal(set) var dismissedBannerVersion: String?

    internal var shouldAutoDownloadAndInstall: Bool {
        automaticallyChecksForUpdates && automaticallyInstallsUpdates
    }

    /// Closure checked before installing and again before terminating to prevent interrupting
    /// an active recording or save dialog.
    public var canTerminateNow: () -> Bool
    /// Closure checked before performing an automatic silent restart while idle.
    /// Defaults to `{ false }` so callers opt in explicitly when no Pins, captures, recordings,
    /// OCR jobs, save dialogs, or app windows are active.
    public var canInstallSilentlyNow: () -> Bool
    /// Called when installation is deferred because `canTerminateNow()` returned `false`.
    public var onBlockedByActiveSession: () -> Void
    /// Called when user-initiated installation encounters a non-cancellation error or an
    /// ineligible install location (never invoked for silent background checks or pre-downloads).
    public var onUserFacingError: ((String) -> Void)?
    /// Called after read-only preflight and signature verification pass to request app termination;
    /// the detached swap helper is spawned during quit via `applyPreparedUpdateOnQuitIfReady(relaunch:)`.
    public var terminateHandler: () -> Void

    /// `false` when the host app's `CFBundleShortVersionString` could not be parsed as a valid
    /// semantic version; in that case all automatic and manual updates fail closed rather than
    /// falling back to `0.0.0`.
    public let hasValidCurrentVersion: Bool

    internal let userDefaults: UserDefaults
    internal let currentVersion: AppSemanticVersion
    internal let resolveCurrentBundleID: @Sendable () -> String
    internal var currentBundleID: String { resolveCurrentBundleID() }
    internal let currentBundleURL: URL
    internal let currentTeamIDProvider: @Sendable () -> String?
    internal let manifestSigningPublicKeyBase64: String?
    internal let transport: any AppUpdateTransport
    internal let checkInterval: TimeInterval
    internal let idleInstallDebounceInterval: TimeInterval
    internal let installEligibilityProvider: @Sendable (URL) -> AppInstallEligibility
    internal let extractHandler: ExtractZipHandler
    internal let verifyHandler: VerifyDownloadedAppHandler
    internal let installHandler: InstallPreparedAppHandler

    private let lifecycleState = OSAllocatedUnfairLock(initialState: LifecycleState())
    private let teardownBag = TeardownBag()

    internal var activeTaskID = UUID()
    internal var isBackgroundUpdateTask = false
    internal var inFlightStagingDirURL: URL?
    internal var drainingCancelledTasks: [UUID: Task<Void, Never>] = [:]
    internal var idleInstallTaskID = UUID()
    internal var attemptedSilentInstallVersion: String?
    internal var pendingInstallOnTerminate: PendingInstallOnTerminate?

    internal var activeTask: Task<Void, Never>? {
        get { lifecycleState.withLock(\.activeTask) }
        set { lifecycleState.withLock { $0.activeTask = newValue } }
    }

    internal var idleInstallTask: Task<Void, Never>? {
        get { lifecycleState.withLock(\.idleInstallTask) }
        set { lifecycleState.withLock { $0.idleInstallTask = newValue } }
    }

    internal var preparedUpdate: PreparedUpdate? {
        get { lifecycleState.withLock(\.preparedUpdate) }
        set { lifecycleState.withLock { $0.preparedUpdate = newValue } }
    }

    public init(
        userDefaults: UserDefaults = .standard,
        currentVersion: AppSemanticVersion? = nil,
        currentVersionStringProvider: () -> String? = {
            Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        },
        currentBundleID: String? = nil,
        currentSigningBundleIDProvider: @escaping @Sendable () -> String? = {
            AppCodeSignatureVerifier.currentAppSigningIdentity()?.bundleID
        },
        currentBundleURL: URL? = nil,
        currentTeamIDProvider: @escaping @Sendable () -> String? = {
            AppCodeSignatureVerifier.currentAppSigningIdentity()?.teamID
        },
        manifestSigningPublicKeyBase64: String? = AppUpdateManager.loadPinnedManifestPublicKey(),
        transport: any AppUpdateTransport = URLSessionAppUpdateTransport(),
        checkInterval: TimeInterval = 86_400,
        idleInstallDebounceInterval: TimeInterval = 3.0,
        installEligibilityProvider: @escaping @Sendable (URL) -> AppInstallEligibility = {
            AppUpdateInstaller.installEligibility(for: $0)
        },
        extractHandler: @escaping ExtractZipHandler = { zipURL, destinationDir in
            try AppUpdateInstaller.extractZip(at: zipURL, to: destinationDir)
        },
        verifyHandler: @escaping VerifyDownloadedAppHandler = { appURL, bundleID, version, teamID in
            try AppCodeSignatureVerifier.verifyDownloadedApp(
                at: appURL,
                expectedBundleID: bundleID,
                expectedVersion: version,
                expectedTeamID: teamID
            )
        },
        installHandler: InstallPreparedAppHandler? = nil,
        canTerminateNow: @escaping @MainActor () -> Bool = { true },
        canInstallSilentlyNow: @escaping @MainActor () -> Bool = { false },
        onBlockedByActiveSession: @escaping @MainActor () -> Void = {},
        onUserFacingError: (@MainActor (String) -> Void)? = nil,
        terminateHandler: @escaping @MainActor () -> Void = {}
    ) {
        self.userDefaults = userDefaults

        if let currentVersion {
            self.currentVersion = currentVersion
            self.hasValidCurrentVersion = true
        } else if let raw = currentVersionStringProvider(),
                  let parsed = AppSemanticVersion(parsing: raw) {
            self.currentVersion = parsed
            self.hasValidCurrentVersion = true
        } else {
            self.currentVersion = AppSemanticVersion(major: 0, minor: 0, patch: 0)
            self.hasValidCurrentVersion = false
        }

        let bundleIDCache = OSAllocatedUnfairLock<String?>(initialState: currentBundleID)
        let fallbackBundleID = Bundle.main.bundleIdentifier ?? "com.lizhichaox.ccx"
        let resolveBundleID: @Sendable () -> String = {
            if let cached = bundleIDCache.withLock({ $0 }) {
                return cached
            }
            let resolved = currentSigningBundleIDProvider() ?? fallbackBundleID
            bundleIDCache.withLock { $0 = resolved }
            return resolved
        }
        self.resolveCurrentBundleID = resolveBundleID
        self.currentBundleURL = currentBundleURL ?? Bundle.main.bundleURL
        self.currentTeamIDProvider = currentTeamIDProvider
        self.manifestSigningPublicKeyBase64 = manifestSigningPublicKeyBase64
        self.transport = transport
        self.checkInterval = checkInterval
        self.idleInstallDebounceInterval = max(0, idleInstallDebounceInterval)
        self.installEligibilityProvider = installEligibilityProvider
        self.extractHandler = extractHandler
        self.verifyHandler = verifyHandler
        self.installHandler = installHandler ?? { verifiedAppURL, targetAppURL, cleanupDirectoryURL, relaunch in
            guard let teamID = currentTeamIDProvider(),
                  let designatedRequirement = AppCodeSignatureVerifier.buildPostExitDeveloperIDRequirementString(
                      bundleID: resolveBundleID(),
                      teamID: teamID,
                      expectedVersion: AppCodeSignatureVerifier.readBundleSemanticVersion(at: verifiedAppURL)
                  )
            else {
                throw AppUpdateError.unsignedCurrentApp
            }
            let stagedURL = try AppUpdateInstaller.stageSiblingApp(
                from: verifiedAppURL,
                nextTo: targetAppURL
            )
            do {
                try AppUpdateInstaller.launchAtomicReplaceAndRelaunch(
                    stagedSiblingAppURL: stagedURL,
                    targetAppURL: targetAppURL,
                    cleanupDirectoryURL: cleanupDirectoryURL,
                    relaunch: relaunch,
                    designatedRequirement: designatedRequirement
                )
            } catch {
                try? FileManager.default.removeItem(at: stagedURL)
                throw error
            }
        }
        self.canTerminateNow = canTerminateNow
        self.canInstallSilentlyNow = canInstallSilentlyNow
        self.onBlockedByActiveSession = onBlockedByActiveSession
        self.onUserFacingError = onUserFacingError
        self.terminateHandler = terminateHandler

        // A legacy check-on-launch default is not consent to contact GitHub.
        self.updateMode = userDefaults.string(forKey: Self.updateModeKey)
            .flatMap(AppUpdateMode.init(rawValue:)) ?? .offline
        self.lastCheckDate = userDefaults.object(forKey: Self.lastCheckDateKey) as? Date
        self.dismissedBannerVersion = userDefaults.string(forKey: Self.dismissedBannerVersionKey)

        let lifecycleState = self.lifecycleState
        teardownBag.register {
            let snapshot = lifecycleState.withLock { state -> LifecycleState in
                let current = state
                state.scheduledCheckTask = nil
                state.idleInstallTask = nil
                state.activeTask = nil
                state.preparedUpdate = nil
                return current
            }
            snapshot.scheduledCheckTask?.cancel()
            snapshot.idleInstallTask?.cancel()
            snapshot.activeTask?.cancel()
            if let preparedStagingDir = snapshot.preparedUpdate?.stagingDirURL {
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: preparedStagingDir)
            }
        }
    }

    deinit {
        teardownBag.drain()
    }

    /// The latest discovered release when available, in progress, ready, or retained after a retryable failure.
    public var availableRelease: AppReleaseInfo? {
        switch state {
        case .available(let release),
             .downloading(let release, _),
             .verifying(let release),
             .readyToInstall(let release),
             .installing(let release):
            return release
        case .failed(_, let release):
            return release
        case .idle, .checking, .upToDate:
            return nil
        }
    }

    /// Whether the menu bar popover should show the compact update banner.
    public var shouldShowPopoverBanner: Bool {
        switch state {
        case .available(let release), .readyToInstall(let release):
            return dismissedBannerVersion != release.version.description
        case .downloading, .verifying, .installing:
            return true
        case .failed(_, let release):
            return release != nil
        case .idle, .checking, .upToDate:
            return false
        }
    }

    /// Whether a check, download, verification, or installation task is currently running.
    public var isBusy: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .available, .readyToInstall, .failed:
            return false
        }
    }

    /// Runs a silent background check if automatic checks are enabled, no update is already
    /// prepared or in progress, and `checkInterval` has elapsed.
    public func checkForUpdatesInBackgroundIfDue(now: Date = Date()) {
        guard hasValidCurrentVersion, automaticallyChecksForUpdates else { return }
        guard !isBusy, preparedUpdate == nil else { return }
        if let lastCheckDate, now.timeIntervalSince(lastCheckDate) < checkInterval {
            return
        }
        performCheckForUpdates(userInitiated: false, now: now)
    }

    /// Checks GitHub Releases for a newer version of CCX.
    public func checkForUpdates(userInitiated: Bool) {
        performCheckForUpdates(userInitiated: userInitiated, now: Date())
    }

    /// Installs `availableRelease`. When the update is already downloaded and verified
    /// (`.readyToInstall`), skips downloading, re-verifies the bundle signature off the main thread
    /// to prevent TOCTOU tampering, and relaunches immediately.
    public func installAvailableUpdate() {
        guard updateMode != .offline, hasValidCurrentVersion, !isBusy, let release = availableRelease else { return }
        guard release.version > currentVersion else {
            clearPreparedUpdate()
            state = .upToDate(checkedAt: Date())
            return
        }

        guard canTerminateNow() else {
            onBlockedByActiveSession()
            return
        }

        let targetAppURL: URL
        switch installEligibilityProvider(currentBundleURL) {
        case .canInstallInPlace(let url):
            targetAppURL = url
        case .manualRequired(let reason):
            let message = AppUpdateError.installLocationNotWritable(reason).errorDescription ?? reason
            state = .failed(message: message, release: release)
            onUserFacingError?(message)
            return
        }

        cancelIdleInstallTask()

        if let prepared = preparedUpdate, prepared.release.version == release.version {
            let taskID = UUID()
            activeTaskID = taskID
            isBackgroundUpdateTask = false
            state = .verifying(release)

            let resolveCurrentBundleID = self.resolveCurrentBundleID
            let currentTeamIDProvider = self.currentTeamIDProvider
            let verifyHandler = self.verifyHandler

            activeTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeTaskID == taskID {
                        self.activeTask = nil
                    }
                    self.drainingCancelledTasks.removeValue(forKey: taskID)
                }

                let reverifySucceeded: Bool
                do {
                    let verifyTask = Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        let expectedBundleID = resolveCurrentBundleID()
                        let expectedTeamID = currentTeamIDProvider()
                        try verifyHandler(prepared.verifiedAppURL, expectedBundleID, release.version, expectedTeamID)
                    }
                    try await withTaskCancellationHandler {
                        try await verifyTask.value
                    } onCancel: {
                        verifyTask.cancel()
                    }
                    reverifySucceeded = true
                } catch is CancellationError {
                    if self.activeTaskID == taskID {
                        self.state = self.preparedUpdate?.release.version == release.version
                            ? .readyToInstall(release)
                            : .available(release)
                    }
                    return
                } catch let error as AppUpdateError where error == .cancelled {
                    if self.activeTaskID == taskID {
                        self.state = self.preparedUpdate?.release.version == release.version
                            ? .readyToInstall(release)
                            : .available(release)
                    }
                    return
                } catch {
                    reverifySucceeded = false
                }

                guard !Task.isCancelled, self.activeTaskID == taskID else { return }

                if !reverifySucceeded {
                    self.clearPreparedUpdate()
                    await self.runDownloadAndVerify(
                        release: release,
                        targetAppURL: targetAppURL,
                        taskID: taskID,
                        autoInstallImmediately: true,
                        silentFailure: false
                    )
                    return
                }

                guard self.preparedUpdate?.release.version == release.version else {
                    self.state = .available(release)
                    return
                }

                guard self.canTerminateNow() else {
                    self.onBlockedByActiveSession()
                    self.state = .readyToInstall(release)
                    return
                }

                let resolvedTargetAppURL: URL
                switch self.installEligibilityProvider(self.currentBundleURL) {
                case .canInstallInPlace(let url):
                    resolvedTargetAppURL = url
                case .manualRequired(let reason):
                    let message = AppUpdateError.installLocationNotWritable(reason).errorDescription ?? reason
                    self.state = .failed(message: message, release: release)
                    self.onUserFacingError?(message)
                    return
                }

                self.pendingInstallOnTerminate = PendingInstallOnTerminate(
                    release: release,
                    targetAppURL: resolvedTargetAppURL,
                    relaunch: true,
                    initiatedSilently: false
                )
                self.state = .installing(release)
                self.terminateHandler()
            }
            return
        }

        startDownloadAndVerify(
            release: release,
            targetAppURL: targetAppURL,
            autoInstallImmediately: true,
            silentFailure: false
        )
    }

    /// Re-evaluates whether a prepared `.readyToInstall` update can be installed silently while
    /// CCX is completely idle, starting or cancelling the debounce timer accordingly.
    public func notifyActivityStateChanged() {
        scheduleSilentInstallIfIdle()
    }

    /// Synchronously applies a prepared update during application termination
    /// (without relaunching by default, or with `relaunch: true` when triggered by an explicit
    /// app relaunch or a pending install-and-restart request).
    @discardableResult
    public func applyPreparedUpdateOnQuitIfReady(relaunch: Bool = false) -> Bool {
        guard updateMode != .offline, hasValidCurrentVersion else {
            pendingInstallOnTerminate = nil
            return false
        }
        let pending = pendingInstallOnTerminate
        pendingInstallOnTerminate = nil

        let release: AppReleaseInfo
        let effectiveRelaunch: Bool
        let targetAppURL: URL

        if let pending {
            if pending.initiatedSilently && !shouldAutoDownloadAndInstall {
                if let prepared = preparedUpdate,
                   prepared.release.version == pending.release.version,
                   FileManager.default.fileExists(atPath: prepared.verifiedAppURL.path)
                {
                    state = .readyToInstall(pending.release)
                } else {
                    clearPreparedUpdate()
                    state = .available(pending.release)
                }
                return false
            }
            guard pending.release.version > currentVersion,
                  let prepared = preparedUpdate,
                  prepared.release.version == pending.release.version
            else {
                return false
            }
            release = pending.release
            effectiveRelaunch = relaunch || pending.relaunch
            switch installEligibilityProvider(currentBundleURL) {
            case .canInstallInPlace(let url) where url.standardizedFileURL == pending.targetAppURL.standardizedFileURL:
                targetAppURL = pending.targetAppURL
            case .canInstallInPlace, .manualRequired:
                if FileManager.default.fileExists(atPath: prepared.verifiedAppURL.path) {
                    state = .readyToInstall(release)
                } else {
                    clearPreparedUpdate()
                    state = .available(release)
                }
                return false
            }
        } else {
            guard shouldAutoDownloadAndInstall,
                  case .readyToInstall(let readyRelease) = state,
                  readyRelease.version > currentVersion,
                  let prepared = preparedUpdate,
                  prepared.release.version == readyRelease.version
            else {
                return false
            }
            release = readyRelease
            effectiveRelaunch = relaunch
            switch installEligibilityProvider(currentBundleURL) {
            case .canInstallInPlace(let url):
                targetAppURL = url
            case .manualRequired:
                return false
            }
        }

        guard let prepared = preparedUpdate, prepared.release.version == release.version else {
            return false
        }

        cancelIdleInstallTask()
        cancelActiveTask()

        var verified = false
        do {
            let expectedTeamID = currentTeamIDProvider()
            try verifyHandler(prepared.verifiedAppURL, currentBundleID, release.version, expectedTeamID)
            verified = true
            try installHandler(prepared.verifiedAppURL, targetAppURL, prepared.stagingDirURL, effectiveRelaunch)
            preparedUpdate = nil
            state = .installing(release)
            return true
        } catch {
            if !verified || !FileManager.default.fileExists(atPath: prepared.verifiedAppURL.path) {
                clearPreparedUpdate()
                state = .available(release)
            } else {
                state = .readyToInstall(release)
            }
            return false
        }
    }

    /// Recovers from `.installing` if `NSApplication` cancels termination before quit-time install runs,
    /// preserving any prepared verified update in `.readyToInstall`.
    public func notifyTerminationCancelled() {
        let pending = pendingInstallOnTerminate
        pendingInstallOnTerminate = nil
        guard case .installing(let release) = state else { return }
        cancelIdleInstallTask()
        cancelActiveTask()
        if pending?.initiatedSilently == true {
            attemptedSilentInstallVersion = release.version.description
        }
        if let prepared = preparedUpdate,
           prepared.release.version == release.version,
           FileManager.default.fileExists(atPath: prepared.verifiedAppURL.path)
        {
            state = .readyToInstall(release)
        } else {
            clearPreparedUpdate()
            state = .available(release)
        }
    }

    /// Cancels any active download, verification, or pending idle-install timer, lets any
    /// in-flight background task clean up its own staging directory safely on exit, and preserves
    /// `.readyToInstall` if already prepared or restores `.available(release)`.
    public func cancelDownload() {
        let release = availableRelease
        pendingInstallOnTerminate = nil
        cancelIdleInstallTask()
        cancelActiveTask()

        if let prepared = preparedUpdate {
            state = .readyToInstall(prepared.release)
        } else if let release {
            state = .available(release)
        } else if case .checking = state {
            state = .idle
        }
    }

    /// Cancels any in-flight update tasks and synchronously removes prepared and in-flight
    /// staging directories when the app is terminating without applying an update.
    public func cleanupUninstalledStagingOnTerminate() {
        let release = availableRelease
        pendingInstallOnTerminate = nil
        cancelIdleInstallTask()
        cancelActiveTask()
        clearPreparedUpdate()
        if let inFlightDir = inFlightStagingDirURL {
            AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: inFlightDir)
            inFlightStagingDirURL = nil
        }
        switch state {
        case .checking:
            state = .idle
        case .downloading, .verifying, .readyToInstall, .installing:
            if let release {
                state = .available(release)
            } else {
                state = .idle
            }
        case .idle, .upToDate, .available, .failed:
            break
        }
    }

    /// Hides the menu bar popover update banner for the currently available version while keeping
    /// the update visible in Settings.
    public func dismissPopoverBanner() {
        guard let release = availableRelease else { return }
        let versionString = release.version.description
        dismissedBannerVersion = versionString
        userDefaults.set(versionString, forKey: Self.dismissedBannerVersionKey)
        if case .failed = state {
            if preparedUpdate?.release.version == release.version {
                state = .readyToInstall(release)
            } else {
                state = .available(release)
            }
        }
    }

    /// Awaits completion of any currently running check/download/install task (for deterministic tests).
    internal func waitForActiveTask() async {
        while let task = activeTask {
            await task.value
        }
    }

    /// Awaits completion of any currently scheduled silent idle-install task (for deterministic tests).
    internal func waitForIdleInstallTask() async {
        while let task = idleInstallTask {
            await task.value
        }
    }

    /// Awaits completion of any previously cancelled tasks still draining their cleanup defers (for deterministic tests).
    internal func waitForPendingCleanupTasks() async {
        while let task = drainingCancelledTasks.values.first {
            await task.value
        }
    }

    internal var userAgent: String {
        "CCX-Updater"
    }

    internal func cancelActiveTask() {
        if let runningTask = activeTask {
            let cancelledTaskID = activeTaskID
            drainingCancelledTasks[cancelledTaskID] = runningTask
            runningTask.cancel()
            activeTask = nil
        }
        activeTaskID = UUID()
    }

    internal func cancelIdleInstallTask() {
        idleInstallTask?.cancel()
        idleInstallTask = nil
        idleInstallTaskID = UUID()
    }

    internal func clearPreparedUpdate() {
        pendingInstallOnTerminate = nil
        if let prepared = preparedUpdate {
            AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: prepared.stagingDirURL)
            preparedUpdate = nil
        }
    }
}
