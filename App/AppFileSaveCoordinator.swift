import AppKit
import CCXCore
import CCXRecord
import Darwin
import UniformTypeIdentifiers

/// Serializes PNG/recording save panels, quick-save exports, recordings folder preferences,
/// and private temporary pasteboard recording storage.
@MainActor
final class AppFileSaveCoordinator {
    typealias RecordingSavePanelPresenter = @MainActor (
        _ result: RecordingResult,
        _ directory: URL,
        _ suggestedFileName: String,
        _ completion: @escaping @MainActor (URL?) -> Void
    ) -> NSWindow?

    typealias RecordingRecoveryPrompt = @MainActor (
        _ title: String,
        _ message: String
    ) -> Bool

    private static let lastSaveDirectoryKey = "CCXLastSaveDirectory"
    private static let recordingsDirectoryKey = "CCXRecordingsDirectory"
    private nonisolated static let maxQuickSaveSuffixAttempts = 9_999
    var pasteboardExpiryTask: Task<Void, Never>?
    var pasteboardExpiryGeneration: UInt64 = 0
    var pasteboardClearGeneration: UInt64 = 0
    var pasteboardRetentionInterval = ClipboardStore.retention24HoursInterval
    private static let fileTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private enum PendingSave {
        case image(CGImage)
        case recording(RecordingResult, (@MainActor (Bool) -> Void)?)
    }

    let clipboardStore: ClipboardStore
    let activityArbiter: ActivityArbiter
    private let userDefaults: UserDefaults
    let pasteboardDirectoryProvider: @Sendable () -> URL
    private let recordingSavePanelPresenter: RecordingSavePanelPresenter?
    private let recordingRecoveryPrompt: RecordingRecoveryPrompt?

    var onNotice: (@MainActor (String, String) -> Void)?
    var onClipboardOrHistoryUpdated: (@MainActor () -> Void)?
    var onRecordingsFolderUpdated: (@MainActor (String, Bool) -> Void)?

    private(set) var isPresentingSavePanel = false
    private weak var activeSavePanel: NSWindow?
    private(set) var activeRecordingSave: RecordingResult?
    private var pendingSaves: [PendingSave] = []

    var hasPendingSaves: Bool { !pendingSaves.isEmpty }
    var pendingSaveCount: Int { pendingSaves.count }
    var hasActiveSaveDialogWindow: Bool { activeSavePanel != nil }

    init(
        clipboardStore: ClipboardStore,
        activityArbiter: ActivityArbiter,
        userDefaults: UserDefaults = .standard,
        pasteboardDirectoryProvider: @escaping @Sendable () -> URL = { AppFileSaveCoordinator.defaultPasteboardRecordingsDirectoryURL() },
        recordingSavePanelPresenter: RecordingSavePanelPresenter? = nil,
        recordingRecoveryPrompt: RecordingRecoveryPrompt? = nil
    ) {
        self.clipboardStore = clipboardStore
        self.activityArbiter = activityArbiter
        self.userDefaults = userDefaults
        self.pasteboardDirectoryProvider = pasteboardDirectoryProvider
        self.recordingSavePanelPresenter = recordingSavePanelPresenter
        self.recordingRecoveryPrompt = recordingRecoveryPrompt
    }

    // MARK: - Active Panel Focus & Termination Cleanup

    @discardableResult
    func focusActiveSavePanelIfPresent() -> Bool {
        guard let activeSavePanel else { return false }
        NSApp.activate()
        activeSavePanel.makeKeyAndOrderFront(nil)
        return true
    }

    func cleanupPendingRecordingSavesOnTerminate() {
        if let activeRecordingSave {
            PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: activeRecordingSave.fileURL)
            self.activeRecordingSave = nil
        }
        for case let .recording(result, _) in pendingSaves {
            PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: result.fileURL)
        }
        pendingSaves.removeAll()
        syncPendingSaveCondition()
    }

    // MARK: - PNG Saving

    func presentSavePanel(for image: CGImage) {
        if activityArbiter.isActive(.snipSession) {
            pendingSaves.append(.image(image))
            syncPendingSaveCondition()
            return
        }
        if isPresentingSavePanel {
            if focusActiveSavePanelIfPresent() {
                onNotice?(
                    CCXL10n.text("Finish Save Dialog First", zh: "请先完成当前保存窗口"),
                    "exclamationmark.circle"
                )
            } else {
                onNotice?(
                    CCXL10n.text("Saving File — Please Wait", zh: "正在保存文件，请稍候"),
                    "exclamationmark.circle"
                )
            }
            return
        }

        let panel = NSSavePanel()
        panel.title = CCXL10n.text("Save Snip", zh: "保存截屏")
        let directory = preferredSaveDirectoryURL()
        if LocalFileAccess.isWritableDirectory(atPath: directory.path) {
            panel.directoryURL = directory
        }
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = Self.defaultPNGFileName(for: Date())
        panel.level = .modalPanel

        isPresentingSavePanel = true
        activeSavePanel = panel
        let panelToken = activityArbiter.begin(.savePanel)
        NSApp.activate()

        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else {
                    panelToken.end()
                    return
                }
                self.isPresentingSavePanel = false
                self.activeSavePanel = nil

                guard response == .OK, let url = panel.url else {
                    panelToken.end()
                    self.drainPendingSavesIfIdle()
                    return
                }
                let directory = url.deletingLastPathComponent()
                if LocalFileAccess.isWritableDirectory(atPath: directory.path) {
                    self.userDefaults.set(directory.path, forKey: Self.lastSaveDirectoryKey)
                }

                let exportToken = self.activityArbiter.begin(.backgroundExport)
                panelToken.end()
                self.drainPendingSavesIfIdle()

                Task.detached(priority: .userInitiated) {
                    defer { exportToken.end() }
                    do {
                        try autoreleasepool {
                            guard let pngData = ClipboardStore.encodePNG(image, scale: 1) else {
                                throw ClipboardStoreError.encodingFailed
                            }
                            try ClipboardStore.writePNGDataAtomically(pngData, to: url)
                        }
                        await MainActor.run { [weak self] in
                            self?.onNotice?(
                                CCXL10n.text("Saved PNG", zh: "已保存 PNG"),
                                "square.and.arrow.down"
                            )
                        }
                    } catch {
                        let description = Self.userFriendlySaveError(error)
                        await MainActor.run { [weak self] in
                            self?.onNotice?(
                                CCXL10n.text("Could Not Save PNG — \(description)", zh: "无法保存 PNG：\(description)"),
                                "exclamationmark.triangle"
                            )
                        }
                    }
                }
            }
        }
    }

    func quickSavePNG(_ image: CGImage) {
        let directory = preferredSaveDirectoryURL()
        let stem = Self.defaultFileStem(for: Date())
        let exportToken = activityArbiter.begin(.backgroundExport)

        Task.detached(priority: .userInitiated) {
            defer { exportToken.end() }
            do {
                try autoreleasepool {
                    guard LocalFileAccess.isWritableDirectory(atPath: directory.path) else {
                        throw ClipboardStoreError.writeFailed
                    }
                    guard let pngData = ClipboardStore.encodePNG(image, scale: 1) else {
                        throw ClipboardStoreError.encodingFailed
                    }
                    _ = try ClipboardStore.writePNGDataExclusively(
                        pngData,
                        in: directory,
                        stem: stem,
                        maxSuffixAttempts: Self.maxQuickSaveSuffixAttempts
                    )
                }
                let folderName = directory.lastPathComponent
                await MainActor.run { [weak self] in
                    self?.onNotice?(
                        CCXL10n.text("Saved to \(folderName)", zh: "已保存到 \(folderName)"),
                        "square.and.arrow.down"
                    )
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.onNotice?(
                        CCXL10n.text("Quick Save Failed — Choose Folder", zh: "快速保存失败，请选择文件夹"),
                        "exclamationmark.triangle"
                    )
                    self.presentSavePanel(for: image)
                }
            }
        }
    }

    // MARK: - Directories & Recordings Folder Preferences

    func preferredSaveDirectoryURL() -> URL {
        if let savedPath = userDefaults.string(forKey: Self.lastSaveDirectoryKey),
           LocalFileAccess.isWritableDirectory(atPath: savedPath) {
            return URL(fileURLWithPath: AtomicFileWriter.normalizedPath(savedPath), isDirectory: true)
        }
        // Desktop and Documents may be automatically synced with iCloud.
        return FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures", isDirectory: true)
    }

    func defaultRecordingsDirectoryURL() -> URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CCX", isDirectory: true)
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies/CCX", isDirectory: true)
    }

    func preferredRecordingsDirectoryURL(createIfNeeded: Bool = false) -> URL {
        if let savedPath = userDefaults.string(forKey: Self.recordingsDirectoryKey) {
            let normalized = AtomicFileWriter.normalizedPath(savedPath)
            if LocalFileAccess.isWritableDirectory(atPath: normalized) {
                return URL(fileURLWithPath: normalized, isDirectory: true)
            }
        }

        let defaultURL = defaultRecordingsDirectoryURL()
        if createIfNeeded, LocalFileAccess.isWritableDirectory(atPath: defaultURL.deletingLastPathComponent().path),
           !AtomicFileWriter.entryExistsOrSymlink(atPath: defaultURL.path) {
            try? FileManager.default.createDirectory(
                at: defaultURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        }
        return defaultURL
    }

    func displayPathForDirectory(_ url: URL) -> String {
        let path = AtomicFileWriter.normalizedPath(url.path)
        let home = AtomicFileWriter.normalizedPath(NSHomeDirectory())
        if path == home {
            return "~"
        }
        let homePrefix = home + "/"
        if path.hasPrefix(homePrefix) {
            return "~/" + path.dropFirst(homePrefix.count)
        }
        return path
    }

    var isUsingCustomRecordingsFolder: Bool {
        guard let savedPath = userDefaults.string(forKey: Self.recordingsDirectoryKey) else {
            return false
        }
        let normalizedSaved = AtomicFileWriter.normalizedPath(savedPath)
        guard LocalFileAccess.isWritableDirectory(atPath: normalizedSaved) else {
            return false
        }
        let defaultPath = AtomicFileWriter.normalizedPath(defaultRecordingsDirectoryURL().path)
        return normalizedSaved != defaultPath
    }

    func currentRecordingsFolderDisplayPath() -> String {
        displayPathForDirectory(preferredRecordingsDirectoryURL(createIfNeeded: false))
    }

    func openRecordingsFolder() {
        let directory = preferredRecordingsDirectoryURL(createIfNeeded: true)
        onRecordingsFolderUpdated?(
            displayPathForDirectory(directory),
            isUsingCustomRecordingsFolder
        )
        guard LocalFileAccess.isWritableDirectory(atPath: directory.path),
              NSWorkspace.shared.open(directory)
        else {
            onNotice?(
                CCXL10n.text("Couldn't Open Recordings Folder", zh: "无法打开录屏目录"),
                "exclamationmark.triangle"
            )
            return
        }
    }

    func resetRecordingsFolder() {
        userDefaults.removeObject(forKey: Self.recordingsDirectoryKey)
        let defaultDirectory = defaultRecordingsDirectoryURL()
        onRecordingsFolderUpdated?(displayPathForDirectory(defaultDirectory), false)
        onNotice?(
            CCXL10n.text("Recordings Folder Reset", zh: "已恢复默认录屏目录"),
            "arrow.counterclockwise"
        )
    }

    func copyRecordingsFolderPath() {
        let path = currentRecordingsFolderDisplayPath()
        guard clipboardStore.copyText(path) else {
            onNotice?(ClipboardStore.CopyResult.failed.message, "exclamationmark.triangle")
            return
        }
        onClipboardOrHistoryUpdated?()
        onNotice?(CCXL10n.text("Copied Folder Path", zh: "已拷贝目录路径"), "doc.on.doc")
    }

    func chooseRecordingsFolder() {
        if isPresentingSavePanel {
            if focusActiveSavePanelIfPresent() {
                onNotice?(
                    CCXL10n.text("Finish Save Dialog First", zh: "请先完成当前保存窗口"),
                    "exclamationmark.circle"
                )
            } else {
                onNotice?(
                    CCXL10n.text("Saving File — Please Wait", zh: "正在保存文件，请稍候"),
                    "exclamationmark.circle"
                )
            }
            return
        }

        let panel = NSOpenPanel()
        panel.title = CCXL10n.text("Choose Recordings Folder", zh: "选择录屏目录")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = CCXL10n.text("Choose", zh: "选择")
        let currentDirectory = preferredRecordingsDirectoryURL(createIfNeeded: true)
        if LocalFileAccess.isWritableDirectory(atPath: currentDirectory.path) {
            panel.directoryURL = currentDirectory
        }
        panel.level = .modalPanel

        isPresentingSavePanel = true
        activeSavePanel = panel
        let panelToken = activityArbiter.begin(.savePanel)
        NSApp.activate()

        panel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else {
                    panelToken.end()
                    return
                }
                self.isPresentingSavePanel = false
                self.activeSavePanel = nil
                defer {
                    self.drainPendingSavesIfIdle()
                    panelToken.end()
                }

                guard response == .OK, let url = panel.url else { return }
                let normalizedPath = AtomicFileWriter.normalizedPath(url.path)
                guard LocalFileAccess.isWritableDirectory(atPath: normalizedPath) else {
                    self.onNotice?(
                        CCXL10n.resource("Choose a writable local folder", table: "Privacy"),
                        "exclamationmark.triangle"
                    )
                    return
                }

                let validatedURL = URL(fileURLWithPath: normalizedPath, isDirectory: true)
                let defaultPath = AtomicFileWriter.normalizedPath(self.defaultRecordingsDirectoryURL().path)
                if normalizedPath == defaultPath {
                    self.userDefaults.removeObject(forKey: Self.recordingsDirectoryKey)
                } else {
                    self.userDefaults.set(normalizedPath, forKey: Self.recordingsDirectoryKey)
                }
                self.onRecordingsFolderUpdated?(
                    self.displayPathForDirectory(validatedURL),
                    normalizedPath != defaultPath
                )
                self.onNotice?(CCXL10n.text("Recordings Folder Updated", zh: "已更新录屏目录"), "folder.fill")
            }
        }
    }

    // MARK: - Recording Save Queue & Pasteboard Staging

    private func syncPendingSaveCondition() {
        activityArbiter.setCondition(.savePanel, active: !pendingSaves.isEmpty)
    }

    func drainPendingSavesIfIdle() {
        guard !isPresentingSavePanel, !activityArbiter.isActive(.snipSession), !pendingSaves.isEmpty else { return }
        let next = pendingSaves.removeFirst()
        switch next {
        case .image(let image): presentSavePanel(for: image)
        case let .recording(result, completion): presentSavePanel(for: result, onComplete: completion)
        }
        syncPendingSaveCondition()
    }

    func presentSavePanel(
        for result: RecordingResult,
        onComplete: (@MainActor (Bool) -> Void)? = nil
    ) {
        if activityArbiter.isActive(.snipSession) || isPresentingSavePanel {
            pendingSaves.append(.recording(result, onComplete))
            syncPendingSaveCondition()
            guard isPresentingSavePanel else { return }
            if focusActiveSavePanelIfPresent() {
                onNotice?(
                    CCXL10n.text("Finish Save Dialog First", zh: "请先完成当前保存窗口"),
                    "exclamationmark.circle"
                )
            } else {
                onNotice?(
                    CCXL10n.text("Saving File — Please Wait", zh: "正在保存文件，请稍候"),
                    "exclamationmark.circle"
                )
            }
            return
        }

        let recordingsDirectory = preferredRecordingsDirectoryURL(createIfNeeded: true)
        let suggestedFileName = Self.defaultRecordingFileName(for: Date(), format: result.format)

        isPresentingSavePanel = true
        activeRecordingSave = result
        let panelToken = activityArbiter.begin(.savePanel)

        let handlePanelSelection: @MainActor (URL?) -> Void = { [weak self] selectedURL in
            guard let self else {
                onComplete?(false)
                panelToken.end()
                return
            }
            self.activeSavePanel = nil

            guard let url = selectedURL else {
                // A standalone recovery panel has no completed HUD to return the file to.
                let keepStandaloneRecording = onComplete == nil && self.promptToKeepRecording(
                    title: CCXL10n.text("Discard Unsaved Recording?", zh: "丢弃尚未保存的录屏？"),
                    message: CCXL10n.text("Choose a location to keep this recording.", zh: "请选择保存位置以保留这段录屏。")
                )
                self.isPresentingSavePanel = false
                if self.activeRecordingSave?.fileURL == result.fileURL {
                    self.activeRecordingSave = nil
                }
                if let onComplete {
                    // Preserve result.fileURL so RecordingCoordinator restores the Completed HUD.
                    onComplete(false)
                } else if keepStandaloneRecording {
                    self.presentSavePanel(for: result)
                } else {
                    PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: result.fileURL)
                }
                self.drainPendingSavesIfIdle()
                panelToken.end()
                return
            }

            // Keep isPresentingSavePanel = true and activeRecordingSave set until the file move
            // (and any failure retry/discard alert) finishes so queued saves never collide.
            let label = result.format.label
            let exportToken = self.activityArbiter.begin(.backgroundExport)
            panelToken.end()

            Task.detached(priority: .userInitiated) {
                defer { exportToken.end() }
                do {
                    try AtomicFileWriter.moveFileAtomically(from: result.fileURL, to: url)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        if self.activeRecordingSave?.fileURL == result.fileURL {
                            self.activeRecordingSave = nil
                        }
                        self.isPresentingSavePanel = false
                        onComplete?(true)
                        self.onNotice?(
                            CCXL10n.text("Saved \(label)", zh: "已保存 \(label)"),
                            "square.and.arrow.down"
                        )
                        self.drainPendingSavesIfIdle()
                    }
                } catch {
                    let description = Self.userFriendlySaveError(error)
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        let shouldChooseAnother = self.promptToKeepRecording(
                            title: CCXL10n.text("Could Not Save \(label)", zh: "无法保存 \(label)"),
                            message: CCXL10n.text(
                                "\(description)\n\nYour recording has been preserved so you can choose another location.",
                                zh: "\(description)\n\n已保留录屏文件，你可以选择其他保存位置。"
                            )
                        )
                        if shouldChooseAnother {
                            self.isPresentingSavePanel = false
                            if self.activeRecordingSave?.fileURL == result.fileURL {
                                self.activeRecordingSave = nil
                            }
                            self.presentSavePanel(for: result, onComplete: onComplete)
                        } else {
                            if self.activeRecordingSave?.fileURL == result.fileURL {
                                self.activeRecordingSave = nil
                            }
                            self.isPresentingSavePanel = false
                            PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: result.fileURL)
                            onComplete?(true) // Explicit discard also relinquishes the completed HUD.
                            self.drainPendingSavesIfIdle()
                        }
                    }
                }
            }
        }

        if let recordingSavePanelPresenter {
            activeSavePanel = recordingSavePanelPresenter(
                result,
                recordingsDirectory,
                suggestedFileName,
                handlePanelSelection
            )
            return
        }

        let panel = NSSavePanel()
        panel.title = CCXL10n.text("Save \(result.format.label)", zh: "保存 \(result.format.label)")
        if LocalFileAccess.isWritableDirectory(atPath: recordingsDirectory.path) {
            panel.directoryURL = recordingsDirectory
        }
        panel.allowedContentTypes = [result.format.utType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggestedFileName
        panel.level = .modalPanel

        activeSavePanel = panel
        NSApp.activate()
        panel.begin { response in
            let url = response == .OK ? panel.url : nil
            Task { @MainActor in
                handlePanelSelection(url)
            }
        }
    }

    private func promptToKeepRecording(title: String, message: String) -> Bool {
        if let recordingRecoveryPrompt { return recordingRecoveryPrompt(title, message) }
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: CCXL10n.text("Choose Another Location…", zh: "选择其他位置…"))
        let discardButton = alert.addButton(withTitle: CCXL10n.text("Discard Recording", zh: "丢弃录屏"))
        discardButton.hasDestructiveAction = true
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return alert.runModal() != .alertSecondButtonReturn
    }

    func quickSaveRecording(_ result: RecordingResult, revealInFinder: Bool) {
        let directory = preferredRecordingsDirectoryURL(createIfNeeded: true)
        let ext = result.format.fileExtension
        let stem = Self.defaultFileStem(for: Date())
        let label = result.format.label
        let folderName = directory.lastPathComponent
        let exportToken = activityArbiter.begin(.backgroundExport)

        Task.detached(priority: .userInitiated) {
            defer { exportToken.end() }
            do {
                guard LocalFileAccess.isWritableDirectory(atPath: directory.path) else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                let targetURL = try AtomicFileWriter.moveFileExclusively(
                    from: result.fileURL,
                    in: directory,
                    stem: stem,
                    fileExtension: ext,
                    maxSuffixAttempts: Self.maxQuickSaveSuffixAttempts
                )
                await MainActor.run { [weak self] in
                    self?.onNotice?(
                        CCXL10n.text("Saved \(label) to \(folderName)", zh: "已保存 \(label) 到 \(folderName)"),
                        "square.and.arrow.down"
                    )
                    if revealInFinder {
                        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.onNotice?(
                        CCXL10n.text("Quick Save Failed — Choose Folder", zh: "快速保存失败，请选择文件夹"),
                        "exclamationmark.triangle"
                    )
                    self.presentSavePanel(for: result)
                }
            }
        }
    }

    // MARK: - File Naming & Error Formatting

    /// Returns `CCX-yyyyMMdd-HHmmss.png` for the given date.
    static func defaultPNGFileName(for date: Date) -> String {
        "\(defaultFileStem(for: date)).png"
    }

    static func defaultRecordingFileName(for date: Date, format: RecordingFormat) -> String {
        "\(defaultFileStem(for: date)).\(format.fileExtension)"
    }

    static func defaultFileStem(for date: Date) -> String {
        "CCX-\(fileTimestampFormatter.string(from: date))"
    }

    nonisolated static func userFriendlySaveError(_ error: Error) -> String {
        if let storeError = error as? ClipboardStoreError, let message = storeError.errorDescription {
            return message
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case CocoaError.fileWriteNoPermission.rawValue:
                return CCXL10n.text(
                    "CCX does not have permission to write to the selected folder.",
                    zh: "CCX 没有权限写入所选文件夹。"
                )
            case CocoaError.fileWriteOutOfSpace.rawValue:
                return CCXL10n.text(
                    "There is not enough free disk space in the selected folder.",
                    zh: "所选文件夹可用磁盘空间不足。"
                )
            case CocoaError.fileWriteVolumeReadOnly.rawValue:
                return CCXL10n.text(
                    "The selected disk or folder is read-only.",
                    zh: "所选磁盘或文件夹为只读状态。"
                )
            case CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue:
                return CCXL10n.text(
                    "The temporary file could not be found.",
                    zh: "找不到临时文件。"
                )
            default:
                break
            }
        }
        return userFriendlyNotice(error.localizedDescription)
    }

    nonisolated static func userFriendlyNotice(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CCXL10n.text("An unexpected error occurred.", zh: "发生意外错误。")
        }
        if trimmed.contains("Error Domain=")
            || trimmed.contains("NSCocoaErrorDomain")
            || trimmed.contains("NSPOSIXErrorDomain")
            || trimmed.contains("NSOSStatusErrorDomain")
            || trimmed.contains("NSURLErrorDomain")
            || trimmed.contains("SCStreamErrorDomain")
        {
            return CCXL10n.text("The operation could not be completed. Please try again.", zh: "操作未能完成，请重试。")
        }
        return trimmed
    }
}
