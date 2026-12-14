import Foundation
import os

// MARK: - Background Check, Download, Verification, and Silent Idle Install Pipeline

extension AppUpdateManager {
    /// Reads an optional pinned base64 Ed25519 manifest public key from `Info.plist`
    /// (`CCXManifestSigningPublicKey`), returning `nil` when missing, blank, or a template placeholder.
    public nonisolated static func loadPinnedManifestPublicKey(
        from infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String? {
        guard let raw = infoDictionary?[manifestSigningPublicKeyInfoKey] as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        let upper = trimmed.uppercased()
        if upper.contains("REPLACE_ME")
            || upper.contains("PLACEHOLDER")
            || upper.contains("TODO")
            || upper.contains("CHANGEME")
            || trimmed.hasPrefix("$(")
            || (trimmed.hasPrefix("<") && trimmed.hasSuffix(">"))
        {
            return nil
        }
        return trimmed
    }

    internal func handleAutoInstallPolicyChanged() {
        if !shouldAutoDownloadAndInstall {
            cancelIdleInstallTask()
            if let pending = pendingInstallOnTerminate, pending.initiatedSilently {
                pendingInstallOnTerminate = nil
                if case .installing(let release) = state, release.version == pending.release.version {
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
            }
            return
        }
        guard hasValidCurrentVersion else {
            cancelIdleInstallTask()
            return
        }
        switch state {
        case .readyToInstall:
            scheduleSilentInstallIfIdle()
        case .available(let release):
            if let prepared = preparedUpdate, prepared.release.version == release.version {
                state = .readyToInstall(release)
                scheduleSilentInstallIfIdle()
            } else if case .canInstallInPlace(let targetAppURL) = installEligibilityProvider(currentBundleURL) {
                startDownloadAndVerify(
                    release: release,
                    targetAppURL: targetAppURL,
                    autoInstallImmediately: false,
                    silentFailure: true
                )
            }
        case .idle, .checking, .upToDate, .downloading, .verifying, .installing, .failed:
            break
        }
    }

    internal func scheduleSilentInstallIfIdle() {
        guard hasValidCurrentVersion,
              shouldAutoDownloadAndInstall,
              case .readyToInstall(let release) = state,
              let prepared = preparedUpdate,
              prepared.release.version == release.version,
              attemptedSilentInstallVersion != release.version.description
        else {
            cancelIdleInstallTask()
            return
        }

        guard canInstallSilentlyNow() else {
            cancelIdleInstallTask()
            return
        }

        guard idleInstallTask == nil else { return }

        let versionString = release.version.description
        let timerID = UUID()
        idleInstallTaskID = timerID
        let debounceInterval = idleInstallDebounceInterval

        idleInstallTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.idleInstallTaskID == timerID {
                    self.idleInstallTask = nil
                }
            }

            if debounceInterval > 0 {
                do {
                    try await Task.sleep(for: .seconds(debounceInterval))
                } catch {
                    return
                }
            }

            guard !Task.isCancelled,
                  self.idleInstallTaskID == timerID,
                  self.activeTask == nil,
                  self.shouldAutoDownloadAndInstall,
                  case .readyToInstall(let currentRelease) = self.state,
                  currentRelease.version == release.version,
                  let currentPrepared = self.preparedUpdate,
                  currentPrepared.release.version == release.version,
                  self.attemptedSilentInstallVersion != versionString,
                  self.canInstallSilentlyNow(),
                  self.canTerminateNow()
            else {
                return
            }

            await self.performSilentIdleInstall(prepared: currentPrepared, timerID: timerID)
        }
    }

    internal func performSilentIdleInstall(prepared: PreparedUpdate, timerID: UUID) async {
        let release = prepared.release
        guard release.version > currentVersion else {
            clearPreparedUpdate()
            state = .upToDate(checkedAt: Date())
            return
        }
        let versionString = release.version.description

        switch installEligibilityProvider(currentBundleURL) {
        case .canInstallInPlace:
            break
        case .manualRequired:
            attemptedSilentInstallVersion = versionString
            return
        }

        let resolveCurrentBundleID = self.resolveCurrentBundleID
        let currentTeamIDProvider = self.currentTeamIDProvider
        let verifyHandler = self.verifyHandler

        do {
            let verifyTask = Task.detached(priority: .utility) {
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
        } catch is CancellationError {
            return
        } catch let error as AppUpdateError where error == .cancelled {
            return
        } catch {
            guard !Task.isCancelled, idleInstallTaskID == timerID else { return }
            attemptedSilentInstallVersion = versionString
            clearPreparedUpdate()
            if case .readyToInstall = state {
                state = .available(release)
            }
            return
        }

        guard !Task.isCancelled,
              idleInstallTaskID == timerID,
              activeTask == nil,
              shouldAutoDownloadAndInstall,
              case .readyToInstall(let currentRelease) = state,
              currentRelease.version == release.version,
              preparedUpdate?.release.version == release.version,
              canInstallSilentlyNow(),
              canTerminateNow()
        else {
            return
        }

        let resolvedTargetAppURL: URL
        switch installEligibilityProvider(currentBundleURL) {
        case .canInstallInPlace(let url):
            resolvedTargetAppURL = url
        case .manualRequired:
            attemptedSilentInstallVersion = versionString
            return
        }

        pendingInstallOnTerminate = PendingInstallOnTerminate(
            release: release,
            targetAppURL: resolvedTargetAppURL,
            relaunch: true,
            initiatedSilently: true
        )
        state = .installing(release)
        terminateHandler()
    }

    internal func startDownloadAndVerify(
        release: AppReleaseInfo,
        targetAppURL: URL,
        autoInstallImmediately: Bool,
        silentFailure: Bool
    ) {
        guard updateMode != .offline else { return }
        cancelIdleInstallTask()
        let taskID = UUID()
        activeTaskID = taskID
        isBackgroundUpdateTask = !autoInstallImmediately
        state = .downloading(release, progress: 0)

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeTaskID == taskID {
                    self.activeTask = nil
                }
                self.drainingCancelledTasks.removeValue(forKey: taskID)
            }
            await self.runDownloadAndVerify(
                release: release,
                targetAppURL: targetAppURL,
                taskID: taskID,
                autoInstallImmediately: autoInstallImmediately,
                silentFailure: silentFailure
            )
        }
    }

    internal func runDownloadAndVerify(
        release: AppReleaseInfo,
        targetAppURL: URL,
        taskID: UUID,
        autoInstallImmediately: Bool,
        silentFailure: Bool
    ) async {
        guard updateMode != .offline, hasValidCurrentVersion, !Task.isCancelled, activeTaskID == taskID else { return }
        isBackgroundUpdateTask = !autoInstallImmediately
        guard release.version > currentVersion else {
            clearPreparedUpdate()
            state = .upToDate(checkedAt: Date())
            return
        }
        state = .downloading(release, progress: 0)

        let transport = self.transport
        let userAgent = self.userAgent
        let resolveCurrentBundleID = self.resolveCurrentBundleID
        let currentTeamIDProvider = self.currentTeamIDProvider
        let manifestSigningPublicKeyBase64 = self.manifestSigningPublicKeyBase64
        let extractHandler = self.extractHandler
        let verifyHandler = self.verifyHandler

        var stagingDirURL: URL?
        var retainedStagingDir = false
        var detachedRemovedStagingDir = false
        defer {
            if !retainedStagingDir, !detachedRemovedStagingDir, let stagingDirURL {
                AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: stagingDirURL)
            }
            if let stagingDirURL, self.inFlightStagingDirURL == stagingDirURL {
                self.inFlightStagingDirURL = nil
            }
        }

        do {
            let stagingDir = try AppUpdateInstaller.createPrivateStagingDirectory()
            stagingDirURL = stagingDir
            self.inFlightStagingDirURL = stagingDir

            try Task.checkCancellation()

            let checksumsData = try await transport.fetchData(
                from: release.checksumsDownloadURL,
                maxBytes: GitHubReleaseParser.maxMetadataBytes,
                userAgent: userAgent
            )
            try Task.checkCancellation()

            if let manifestSigningPublicKeyBase64 {
                guard let signatureURL = release.checksumsSignatureDownloadURL else {
                    throw AppUpdateError.manifestSignatureInvalid
                }
                let signatureData = try await transport.fetchData(
                    from: signatureURL,
                    maxBytes: AppUpdateManifestVerifier.maxSignatureBytes,
                    userAgent: userAgent
                )
                try Task.checkCancellation()
                try AppUpdateManifestVerifier.verifyDetachedSignature(
                    manifestData: checksumsData,
                    signatureData: signatureData,
                    publicKeyBase64: manifestSigningPublicKeyBase64
                )
            }

            guard let checksumsText = String(data: checksumsData, encoding: .utf8),
                  let expectedSHA256 = AppUpdateChecksumVerifier.parseExpectedSHA256(
                      forAssetName: release.zipAssetName,
                      from: checksumsText
                  )
            else {
                throw AppUpdateError.missingChecksumEntry
            }

            let zipFileURL = stagingDir.appendingPathComponent(release.zipAssetName, isDirectory: false)
            try await transport.downloadFile(
                from: release.zipDownloadURL,
                to: zipFileURL,
                maxBytes: GitHubReleaseParser.maxArchiveBytes,
                expectedBytesHint: release.zipAssetSize,
                userAgent: userAgent
            ) { [weak self] progress in
                let clamped = min(max(progress, 0), 1)
                Task { @MainActor [weak self] in
                    guard let self, self.activeTaskID == taskID else { return }
                    if case .downloading = self.state {
                        self.state = .downloading(release, progress: clamped)
                    }
                }
            }
            try Task.checkCancellation()

            guard self.activeTaskID == taskID else { return }
            self.state = .verifying(release)

            let extractDirURL = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            let priority: TaskPriority = autoInstallImmediately ? .userInitiated : .utility
            let detachedRemovedLock = OSAllocatedUnfairLock(initialState: false)
            let extractTask = Task.detached(priority: priority) { () throws -> URL in
                var completedNormally = false
                defer {
                    if !completedNormally && Task.isCancelled {
                        AppUpdateInstaller.removeOwnedStagingDirectoryIfPresent(at: stagingDir)
                        detachedRemovedLock.withLock { $0 = true }
                    }
                }
                try Task.checkCancellation()
                try AppUpdateChecksumVerifier.verifyFile(at: zipFileURL, expectedHex: expectedSHA256)
                try Task.checkCancellation()

                guard PrivateFileSecurity.ensurePrivateDirectory(at: extractDirURL) else {
                    throw AppUpdateError.extractionFailed
                }
                let extractedAppURL = try extractHandler(zipFileURL, extractDirURL)
                try Task.checkCancellation()

                let expectedBundleID = resolveCurrentBundleID()
                let expectedTeamID = currentTeamIDProvider()
                try verifyHandler(extractedAppURL, expectedBundleID, release.version, expectedTeamID)
                _ = PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: zipFileURL)
                completedNormally = true
                return extractedAppURL
            }
            let verifiedAppURL: URL
            do {
                verifiedAppURL = try await withTaskCancellationHandler {
                    try await extractTask.value
                } onCancel: {
                    extractTask.cancel()
                }
            } catch {
                detachedRemovedStagingDir = detachedRemovedLock.withLock { $0 }
                throw error
            }

            try Task.checkCancellation()
            guard self.activeTaskID == taskID else { return }

            self.clearPreparedUpdate()
            self.preparedUpdate = PreparedUpdate(
                release: release,
                verifiedAppURL: verifiedAppURL,
                stagingDirURL: stagingDir,
                targetAppURL: targetAppURL
            )
            retainedStagingDir = true
            if self.inFlightStagingDirURL == stagingDir {
                self.inFlightStagingDirURL = nil
            }

            if !autoInstallImmediately {
                self.state = .readyToInstall(release)
                self.scheduleSilentInstallIfIdle()
                return
            }

            guard self.canTerminateNow() else {
                self.state = .readyToInstall(release)
                self.onBlockedByActiveSession()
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
        } catch is CancellationError {
            if self.activeTaskID == taskID {
                if let prepared = self.preparedUpdate, prepared.release.version == release.version {
                    self.state = .readyToInstall(release)
                } else {
                    self.state = .available(release)
                }
            }
        } catch let error as AppUpdateError where error == .cancelled {
            if self.activeTaskID == taskID {
                if let prepared = self.preparedUpdate, prepared.release.version == release.version {
                    self.state = .readyToInstall(release)
                } else {
                    self.state = .available(release)
                }
            }
        } catch {
            if self.activeTaskID == taskID {
                if silentFailure {
                    self.state = .available(release)
                } else {
                    let message = Self.friendlyErrorMessage(for: error)
                    self.state = .failed(message: message, release: release)
                    self.onUserFacingError?(message)
                }
            }
        }
    }

    internal func performCheckForUpdates(userInitiated: Bool, now: Date) {
        guard updateMode != .offline, userInitiated || automaticallyChecksForUpdates else { return }
        guard hasValidCurrentVersion else {
            if userInitiated {
                let message = AppUpdateError.invalidBundleMetadata.errorDescription
                    ?? AppUpdateInstaller.Messages.genericUpdateFailed
                state = .failed(message: message, release: nil)
                onUserFacingError?(message)
            } else {
                state = .idle
            }
            return
        }
        switch state {
        case .downloading, .verifying, .installing:
            return
        case .checking:
            guard userInitiated else { return }
            cancelActiveTask()
        case .idle, .upToDate, .available, .readyToInstall, .failed:
            break
        }

        cancelIdleInstallTask()
        let previousRelease = availableRelease
        let taskID = UUID()
        activeTaskID = taskID
        isBackgroundUpdateTask = !userInitiated
        state = .checking

        let transport = self.transport
        let userAgent = self.userAgent
        let currentVersion = self.currentVersion

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeTaskID == taskID {
                    self.activeTask = nil
                }
                self.drainingCancelledTasks.removeValue(forKey: taskID)
            }

            do {
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, self.updateMode != .offline else { return }
                let data = try await transport.fetchData(
                    from: AppUpdateURLPolicy.latestReleaseAPIURL,
                    maxBytes: GitHubReleaseParser.maxMetadataBytes,
                    userAgent: userAgent
                )
                try Task.checkCancellation()
                guard self.activeTaskID == taskID else { return }

                let result = try GitHubReleaseParser.parseLatestRelease(
                    data: data,
                    currentVersion: currentVersion
                )

                self.lastCheckDate = now
                self.userDefaults.set(now, forKey: Self.lastCheckDateKey)

                switch result {
                case .upToDate:
                    self.clearPreparedUpdate()
                    self.state = .upToDate(checkedAt: now)
                case .updateAvailable(let release):
                    if userInitiated {
                        self.dismissedBannerVersion = nil
                        self.userDefaults.removeObject(forKey: Self.dismissedBannerVersionKey)
                    }

                    if let prepared = self.preparedUpdate,
                       prepared.release.version == release.version,
                       prepared.release.zipDownloadURL == release.zipDownloadURL,
                       prepared.release.checksumsDownloadURL == release.checksumsDownloadURL,
                       prepared.release.checksumsSignatureDownloadURL == release.checksumsSignatureDownloadURL,
                       FileManager.default.fileExists(atPath: prepared.verifiedAppURL.path)
                    {
                        self.preparedUpdate = PreparedUpdate(
                            release: release,
                            verifiedAppURL: prepared.verifiedAppURL,
                            stagingDirURL: prepared.stagingDirURL,
                            targetAppURL: prepared.targetAppURL
                        )
                        self.state = .readyToInstall(release)
                        self.scheduleSilentInstallIfIdle()
                        return
                    }

                    self.clearPreparedUpdate()
                    if self.attemptedSilentInstallVersion != release.version.description {
                        self.attemptedSilentInstallVersion = nil
                    }

                    if self.shouldAutoDownloadAndInstall,
                       case .canInstallInPlace(let targetAppURL) = self.installEligibilityProvider(self.currentBundleURL) {
                        await self.runDownloadAndVerify(
                            release: release,
                            targetAppURL: targetAppURL,
                            taskID: taskID,
                            autoInstallImmediately: false,
                            silentFailure: !userInitiated
                        )
                    } else {
                        self.state = .available(release)
                    }
                }
            } catch is CancellationError {
                guard self.activeTaskID == taskID else { return }
                if let prepared = self.preparedUpdate {
                    self.state = .readyToInstall(prepared.release)
                } else if let previousRelease {
                    self.state = .available(previousRelease)
                } else {
                    self.state = .idle
                }
            } catch let error as AppUpdateError where error == .cancelled {
                guard self.activeTaskID == taskID else { return }
                if let prepared = self.preparedUpdate {
                    self.state = .readyToInstall(prepared.release)
                } else if let previousRelease {
                    self.state = .available(previousRelease)
                } else {
                    self.state = .idle
                }
            } catch {
                guard self.activeTaskID == taskID else { return }
                if userInitiated {
                    self.state = .failed(
                        message: Self.friendlyErrorMessage(for: error),
                        release: previousRelease
                    )
                } else if let prepared = self.preparedUpdate {
                    self.state = .readyToInstall(prepared.release)
                } else {
                    self.state = .idle
                }
            }
        }
    }

    internal static func friendlyErrorMessage(for error: Error) -> String {
        if let updateError = error as? AppUpdateError, let description = updateError.errorDescription {
            return description
        }
        if error is CancellationError {
            return AppUpdateError.cancelled.errorDescription
                ?? CCXL10n.text("Update cancelled.", zh: "已取消更新")
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return AppUpdateError.cancelled.errorDescription
                    ?? CCXL10n.text("Update cancelled.", zh: "已取消更新")
            }
            return AppUpdateError.networkUnavailable.errorDescription
                ?? CCXL10n.text("Can't reach GitHub. Check network.", zh: "无法连接 GitHub，请检查网络")
        }
        return AppUpdateInstaller.Messages.genericUpdateFailed
    }
}
