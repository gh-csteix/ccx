import CCXCore
import CCXRecord
import Foundation

extension AppFileSaveCoordinator {
    private nonisolated static let maxRetainedPasteboardRecordings = 3
    private nonisolated static let pasteboardCleanupQueue = DispatchQueue(
        label: "com.lizhichaox.ccx.pasteboard-cleanup",
        qos: .utility
    )

    func copyRecordingToPasteboard(_ result: RecordingResult) {
        let stem = Self.defaultFileStem(for: Date())
        let ext = result.format.fileExtension
        let label = result.format.label
        let exportToken = activityArbiter.begin(.backgroundExport)
        let revision = clipboardStore.clipboardRevision
        let generation = pasteboardClearGeneration
        let pasteDirProvider = pasteboardDirectoryProvider

        Self.pasteboardCleanupQueue.async { [weak self] in
            do {
                let pasteDir = pasteDirProvider()
                guard AtomicFileWriter.ensurePrivateDirectory(at: pasteDir) else {
                    throw CocoaError(.fileWriteNoPermission)
                }

                var candidate = pasteDir.appendingPathComponent("\(stem).\(ext)")
                if AtomicFileWriter.entryExistsOrSymlink(atPath: candidate.path) {
                    candidate = pasteDir.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8)).\(ext)")
                }
                let destURL = candidate
                try PrivateFileSecurity.copyPrivateFileExclusively(from: result.fileURL, to: destURL)
                Task { @MainActor [weak self] in
                    defer { exportToken.end() }
                    guard let self else { return }
                    let changed = self.clipboardStore.clipboardRevision != revision || generation != self.pasteboardClearGeneration
                    guard !changed, PrivateFileSecurity.isOwnedRegularFile(at: destURL, requireMode: 0o600, allowHardLinks: false),
                          self.clipboardStore.copyFileURL(destURL) else {
                        PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: destURL)
                        let issue: ClipboardStore.CopyResult = changed ? .changed : .failed
                        self.onNotice?(issue.message, "exclamationmark.triangle")
                        self.presentSavePanel(for: result)
                        return
                    }
                    PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: result.fileURL)
                    if self.clipboardStore.retentionPolicy == .clearAfter24Hours {
                        self.schedulePruneExpiredPasteboardRecordings()
                    } else {
                        Self.pasteboardCleanupQueue.async {
                            AtomicFileWriter.prunePrivateEntries(in: pasteDir, keepingLatest: Self.maxRetainedPasteboardRecordings)
                        }
                    }
                    self.onClipboardOrHistoryUpdated?()
                    self.onNotice?(CCXL10n.text("Copied \(label)", zh: "已拷贝 \(label)"), "doc.on.doc")
                }
            } catch {
                Task { @MainActor [weak self] in
                    defer { exportToken.end() }
                    guard let self else { return }
                    self.onNotice?(
                        CCXL10n.text("Copy Failed — Choose Save Location", zh: "拷贝失败，请选择保存位置"),
                        "exclamationmark.triangle"
                    )
                    self.presentSavePanel(for: result)
                }
            }
        }
    }

    // MARK: - Pasteboard Cache Helpers

    var pasteboardRecordingsDirectoryURL: URL {
        pasteboardDirectoryProvider()
    }

    func scheduleStartupPasteboardCleanup(olderThan maxAge: TimeInterval = 86_400) {
        schedulePruneExpiredPasteboardRecordings(olderThan: maxAge)
    }

    private func cancelPasteboardExpiry() {
        pasteboardExpiryGeneration &+= 1
        pasteboardExpiryTask?.cancel()
        pasteboardExpiryTask = nil
    }

    /// The recording cache can outlive the last snip. Wake only when its next file expires.
    func schedulePruneExpiredPasteboardRecordings(olderThan maxAge: TimeInterval? = nil, now: Date = Date()) {
        cancelPasteboardExpiry()
        let generation = pasteboardExpiryGeneration
        let age = maxAge ?? pasteboardRetentionInterval
        let dir = pasteboardDirectoryProvider()
        Self.pasteboardCleanupQueue.async { [weak self] in
            AtomicFileWriter.prunePrivateEntries(in: dir, keepingLatest: Self.maxRetainedPasteboardRecordings)
            let next = AtomicFileWriter.cleanupPrivateEntries(in: dir, olderThan: age, now: now)
            Task { @MainActor [weak self] in
                guard let self, self.pasteboardExpiryGeneration == generation,
                      self.clipboardStore.retentionPolicy == .clearAfter24Hours, let next else { return }
                self.pasteboardExpiryTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(max(0.01, next.timeIntervalSinceNow)))
                    } catch { return }
                    guard let self, generation == self.pasteboardExpiryGeneration,
                          self.clipboardStore.retentionPolicy == .clearAfter24Hours else { return }
                    self.schedulePruneExpiredPasteboardRecordings(olderThan: age)
                    self.onClipboardOrHistoryUpdated?()
                }
            }
        }
    }

    static func shouldClearPasteboardRecordings(for policy: SnipHistoryRetention) -> Bool {
        policy == .clearOnQuit || policy == .disabled
    }

    func scheduleClearPasteboardRecordings() {
        pasteboardClearGeneration &+= 1
        cancelPasteboardExpiry()
        let dir = pasteboardDirectoryProvider()
        Self.pasteboardCleanupQueue.async {
            AtomicFileWriter.clearPrivateEntries(in: dir)
        }
    }

    func clearPasteboardRecordingsSynchronously() {
        pasteboardClearGeneration &+= 1
        cancelPasteboardExpiry()
        let dir = pasteboardDirectoryProvider()
        Self.pasteboardCleanupQueue.sync {
            AtomicFileWriter.clearPrivateEntries(in: dir)
        }
    }

    func clearPasteboardRecordingsIfNeededOnTerminate() {
        guard Self.shouldClearPasteboardRecordings(for: clipboardStore.retentionPolicy) else { return }
        clearPasteboardRecordingsSynchronously()
        if clipboardStore.ownsCurrentPasteboardContent {
            clipboardStore.clearClipboard()
        }
    }

    func handleRetentionPolicyChanged(_ policy: SnipHistoryRetention) {
        if Self.shouldClearPasteboardRecordings(for: policy) {
            scheduleClearPasteboardRecordings()
        } else if policy == .clearAfter24Hours {
            schedulePruneExpiredPasteboardRecordings()
        } else {
            cancelPasteboardExpiry()
        }
    }

    func flushPasteboardCleanupForTesting() {
        Self.pasteboardCleanupQueue.sync {}
    }

    nonisolated static func measurePasteboardCacheBytes(in directory: URL) -> UInt64 {
        pasteboardCleanupQueue.sync {
            AppResourceMonitor.totalRegularFilesByteSize(in: [directory])
        }
    }

    nonisolated static func defaultPasteboardRecordingsDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("CCXPasteboard", isDirectory: true)
    }
}
