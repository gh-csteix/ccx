import AppKit
import CoreGraphics
import Foundation

/// Pasteboard access plus a bounded, newest-first history of recent snips.
@MainActor
public final class ClipboardStore {
    /// Default total uncompressed RGBA memory budget for in-memory snip history (160 MB).
    public nonisolated static let defaultMaxHistoryMemoryBytes = 160 * 1024 * 1024
    /// Expiration window applied when `retentionPolicy == .clearAfter24Hours`.
    public nonisolated static let retention24HoursInterval: TimeInterval = 24 * 60 * 60
    /// Safety cap on the delay for a single expiration, including after a clock rollback.
    public nonisolated static let defaultExpirationTimerInterval = retention24HoursInterval
    public nonisolated static let defaultExpirationTimerTolerance: TimeInterval = 5
    /// Convention pasteboard marker honored by 3rd-party clipboard managers (Paste, Raycast, Maccy, Alfred)
    /// to skip indexing transient or private copies.
    public nonisolated static let transientPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    /// Convention pasteboard marker honored by 3rd-party clipboard managers (1Password, Maccy, Paste,
    /// Raycast, Alfred) to conceal sensitive copies from clipboard history.
    public nonisolated static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// All markers written when Private Clipboard (`concealFromClipboardManagers`) is active.
    internal nonisolated static let concealmentPasteboardTypes: [NSPasteboard.PasteboardType] = [
        transientPasteboardType,
        concealedPasteboardType,
    ]
    /// Upper bound on text characters extracted from the pasteboard for floating text pins.
    public nonisolated static let maxPinTextLength = 100_000
    nonisolated static let maxDecodeFileBytes = 100 * 1024 * 1024 // 100 MB
    nonisolated static let maxDecodeDimension = 32_768
    nonisolated static let maxDecodePixels = 100_000_000 // 100 MP
    /// Resident overhead (~9 KB) charged for fingerprint and metadata on disk-backed history entries.
    nonisolated static let diskBackedEntryOverheadBytes = 9_216
    internal nonisolated static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    private static let retentionDefaultsKey = "CCXSnipHistoryRetention"
    private static let concealDefaultsKey = "CCXConcealClipboardFromManagers"

    public let maxHistoryCount: Int
    public let maxHistoryMemoryBytes: Int
    /// Maximum delay before re-evaluating the earliest 24-hour expiration.
    public let expirationTimerInterval: TimeInterval
    /// Controls how long recent snips remain stored on disk and in memory.
    public var retentionPolicy: SnipHistoryRetention {
        didSet {
            guard retentionPolicy != oldValue else { return }
            userDefaults?.set(retentionPolicy.rawValue, forKey: Self.retentionDefaultsKey)
            switch retentionPolicy {
            case .disabled:
                clearHistory()
            case .clearOnQuit:
                transitionToInMemoryOnlyHistory()
            case .clearAfter24Hours:
                pruneExpiredHistoryIfNeeded(now: nowProvider())
                if oldValue == .clearOnQuit {
                    persistUnbackedHistoryEntriesToDisk()
                }
            case .keep20:
                if oldValue == .clearOnQuit {
                    persistUnbackedHistoryEntriesToDisk()
                }
            }
            syncExpirationTimer()
        }
    }
    /// When enabled, copies written by CCX tag every written item with both
    /// `org.nspasteboard.TransientType` and `org.nspasteboard.ConcealedType`.
    public var concealFromClipboardManagers: Bool {
        didSet {
            guard concealFromClipboardManagers != oldValue else { return }
            userDefaults?.set(concealFromClipboardManagers, forKey: Self.concealDefaultsKey)
        }
    }
    /// Most recent snip first, capped at `maxHistoryCount` and `maxHistoryMemoryBytes`.
    public private(set) var history: [SnipHistoryEntry] = []
    /// Invoked on the main actor whenever `history` changes (snip recorded, cleared, or loaded from disk).
    public var onHistoryChanged: (() -> Void)?
    /// Invoked on the main actor whenever `pruneExpiredHistoryIfNeeded` runs under `.clearAfter24Hours`
    /// (including after wake and changes to the system clock) so callers can also prune aged temporary exports.
    public var onExpiredEntriesPruned: (() -> Void)?

    /// A promised image could not be supplied in either supported format.
    public var onDeferredCopyFailed: (() -> Void)?

    /// Clock provider injectable in tests for deterministic 24-hour timer expiration verification.
    internal var nowProvider: @Sendable () -> Date = Date.init

    internal let pasteboard: any ClipboardPasteboard
    private let diskStore: SnipHistoryDiskStore?
    private let userDefaults: UserDefaults?
    private var expirationTimer: Timer?
    private var expirationDeadline: Date?
    private let timerCleanup = TeardownBag()
    private var clockObservers: TeardownBag?
    private var isTerminating = false
    private var clearGeneration: UInt64 = 0
    internal var cachedBadge: (changeCount: Int, badge: ClipboardPinBadge)?
    private var latestSnipPasteboardChangeCount: Int?
    internal var lastOwnedPasteboardChangeCount: Int?
    internal var cachedCopiedImageIdentity: (changeCount: Int, identity: PinContentIdentity)?

    public static func defaultHistoryDirectoryURL() -> URL {
        SnipHistoryDiskStore.defaultDirectoryURL()
    }

    public convenience init(
        maxHistoryCount: Int = 20,
        historyDirectoryURL: URL? = nil,
        maxHistoryMemoryBytes: Int = ClipboardStore.defaultMaxHistoryMemoryBytes,
        userDefaults: UserDefaults? = nil,
        expirationTimerInterval: TimeInterval = ClipboardStore.defaultExpirationTimerInterval
    ) {
        self.init(
            maxHistoryCount: maxHistoryCount,
            pasteboard: SystemClipboardPasteboard(.general),
            historyDirectoryURL: historyDirectoryURL,
            maxHistoryMemoryBytes: maxHistoryMemoryBytes,
            userDefaults: userDefaults,
            expirationTimerInterval: expirationTimerInterval
        )
    }

    /// Creates a store backed by a custom pasteboard (useful for isolated unit tests).
    public init(
        maxHistoryCount: Int = 20,
        pasteboard: any ClipboardPasteboard,
        historyDirectoryURL: URL? = nil,
        maxHistoryMemoryBytes: Int = ClipboardStore.defaultMaxHistoryMemoryBytes,
        userDefaults: UserDefaults? = nil,
        expirationTimerInterval: TimeInterval = ClipboardStore.defaultExpirationTimerInterval
    ) {
        self.maxHistoryCount = max(0, maxHistoryCount)
        self.maxHistoryMemoryBytes = max(0, maxHistoryMemoryBytes)
        self.expirationTimerInterval = (expirationTimerInterval.isFinite && expirationTimerInterval > 0)
            ? expirationTimerInterval
            : Self.defaultExpirationTimerInterval
        self.pasteboard = pasteboard
        self.userDefaults = userDefaults
        self.retentionPolicy = Self.loadRetentionPolicy(from: userDefaults)
        self.concealFromClipboardManagers = (userDefaults?.object(forKey: Self.concealDefaultsKey) as? Bool) ?? true

        if let historyDirectoryURL, self.maxHistoryCount > 0 {
            let store = SnipHistoryDiskStore(directoryURL: historyDirectoryURL)
            self.diskStore = store
            if self.retentionPolicy == .disabled || self.retentionPolicy == .clearOnQuit {
                store.clearAll()
            } else {
                loadPersistedHistory(from: store)
            }
        } else {
            self.diskStore = nil
        }

        syncExpirationTimer()
    }

    private static func loadRetentionPolicy(from defaults: UserDefaults?) -> SnipHistoryRetention {
        guard let raw = defaults?.string(forKey: retentionDefaultsKey),
              let parsed = SnipHistoryRetention(rawValue: raw)
        else {
            return .keep20
        }
        return parsed
    }

    private var shouldPersistHistoryToDisk: Bool {
        diskStore != nil && retentionPolicy != .clearOnQuit && retentionPolicy != .disabled
    }

    /// Exposed for tests verifying timer scheduling, tolerance, and deinit cleanup.
    internal var expirationTimerForTesting: Timer? {
        expirationTimer
    }

    /// Whether the pasteboard currently holds any clearable content (images, text, or file URLs such as MP4/MOV recordings).
    public var hasPasteboardContent: Bool {
        pasteboard.hasAnyContent()
    }

    /// Whether the pasteboard has changed since the most recent snip was recorded (or no snip exists).
    public var hasClipboardChangedSinceLatestSnip: Bool {
        guard let latestSnipPasteboardChangeCount else { return true }
        return pasteboard.changeCount != latestSnipPasteboardChangeCount
    }

    /// Whether the current pasteboard contents were written by CCX and have not been
    /// overwritten by another application.
    public var ownsCurrentPasteboardContent: Bool {
        guard let lastOwnedPasteboardChangeCount else { return false }
        return pasteboard.changeCount == lastOwnedPasteboardChangeCount
    }

    @discardableResult
    public func recordSnip(image: CGImage, scale: CGFloat, screenRect: CGRect) -> SnipHistoryEntry? {
        recordSnipInternal(
            image: image,
            scale: scale,
            screenRect: screenRect,
            preEncodedPNG: nil,
            notifyHistoryChanged: true
        )
    }

    /// Records a snip in history and copies it to the pasteboard while encoding PNG only once
    /// across both pasteboard writing and background history persistence.
    @discardableResult
    public func recordAndCopyImage(_ image: CGImage, scale: CGFloat, screenRect: CGRect) -> SnipHistoryEntry? {
        recordAndCopyImageWithResult(image, scale: scale, screenRect: screenRect).entry
    }

    /// History can be disabled or full even when a pasteboard write succeeds.
    public func recordAndCopyImageWithResult(
        _ image: CGImage, scale: CGFloat, screenRect: CGRect
    ) -> (entry: SnipHistoryEntry?, copied: Bool) {
        let deferred = deferredImage(for: image, scale: scale)
        let png = deferred == nil ? Self.encodePNG(image, scale: scale) : nil
        let entry = recordSnipInternal(
            image: image,
            scale: scale,
            screenRect: screenRect,
            preEncodedPNG: png,
            deferredPNG: deferred,
            notifyHistoryChanged: false
        )
        let copied: Bool
        if let deferred {
            let identity = entry?.pinIdentity ?? .image(ImageFingerprint(image: image))
            copied = writeDeferred(deferred, identity: identity)
        } else if let png {
            let identity = entry?.pinIdentity ?? .image(ImageFingerprint(image: image))
            copied = writePNG(png, scale: scale, identity: identity)
        } else {
            copied = copyImage(image, scale: scale, historyEntryID: entry?.id)
        }
        if entry != nil {
            if copied { latestSnipPasteboardChangeCount = pasteboard.changeCount }
            onHistoryChanged?()
        }
        return (entry, copied)
    }

    /// Returns `true` when `image`'s row stride is substantially wider than its own pixel width,
    /// indicating an undetached `CGImage.cropping(to:)` sub-image retaining a much larger parent bitmap.
    internal nonisolated static func isOversizedBackingImage(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }
        let bytesPerPixel = max(4, (image.bitsPerPixel + 7) / 8)
        let (tightRowBytes, overflow) = image.width.multipliedReportingOverflow(by: bytesPerPixel)
        guard !overflow else { return true }
        let maxCompactRowBytes = max(tightRowBytes + 256, tightRowBytes * 2)
        return image.bytesPerRow > maxCompactRowBytes
    }

    private func recordSnipInternal(
        image: CGImage,
        scale: CGFloat,
        screenRect: CGRect,
        preEncodedPNG: Data?,
        deferredPNG: DeferredClipboardImage? = nil,
        notifyHistoryChanged: Bool
    ) -> SnipHistoryEntry? {
        guard maxHistoryCount > 0, retentionPolicy != .disabled else { return nil }
        latestSnipPasteboardChangeCount = pasteboard.changeCount

        let baseEntry = SnipHistoryEntry(
            timestamp: nowProvider(),
            image: image,
            scale: scale,
            screenRect: screenRect
        )
        let entry: SnipHistoryEntry
        // Only perform a synchronous PNG decode round-trip when `image` is an undetached sub-image
        // with an oversized backing stride so normal/detached snapshots avoid main-thread decode stalls.
        if let preEncodedPNG,
           Self.isOversizedBackingImage(image),
           let compactImage = Self.decode(preEncodedPNG)?.0
        {
            entry = SnipHistoryEntry(
                id: baseEntry.id,
                timestamp: baseEntry.timestamp,
                pixelWidth: compactImage.width,
                pixelHeight: compactImage.height,
                thumbnail: baseEntry.thumbnail,
                fingerprint: baseEntry.fingerprint,
                scale: baseEntry.scale,
                screenRect: baseEntry.screenRect,
                backingFileURL: nil,
                inMemoryImage: compactImage
            )
        } else {
            entry = baseEntry
        }

        history.insert(entry, at: 0)
        trimHistoryToLimits()
        syncExpirationTimer()
        if shouldPersistHistoryToDisk, let diskStore {
            let startGeneration = clearGeneration
            let onPersistedToDisk: @Sendable (UUID, URL) -> Void = { [weak self] entryID, pngURL in
                Task { @MainActor [weak self] in
                    self?.compactHistoryEntryToDisk(id: entryID, pngURL: pngURL, expectedGeneration: startGeneration)
                }
            }
            diskStore.save(
                entry: entry,
                manifest: currentManifest(),
                preEncodedPNG: preEncodedPNG,
                deferredPNG: deferredPNG,
                onPersistedToDisk: onPersistedToDisk
            )
        }
        if notifyHistoryChanged {
            onHistoryChanged?()
        }
        return entry
    }

    private func compactHistoryEntryToDisk(id: UUID, pngURL: URL, expectedGeneration: UInt64) {
        guard clearGeneration == expectedGeneration,
              shouldPersistHistoryToDisk,
              let index = history.firstIndex(where: { $0.id == id })
        else { return }
        let existing = history[index]
        history[index] = SnipHistoryEntry(
            id: existing.id,
            timestamp: existing.timestamp,
            pixelWidth: existing.pixelWidth,
            pixelHeight: existing.pixelHeight,
            thumbnail: existing.thumbnail,
            fingerprint: existing.fingerprint,
            scale: existing.scale,
            screenRect: existing.screenRect,
            backingFileURL: pngURL,
            inMemoryImage: nil
        )
        onHistoryChanged?()
    }

    /// Transitions existing history strictly into RAM (bounded by `maxHistoryMemoryBytes`)
    /// and immediately purges `RecentSnips` on disk so `.clearOnQuit` leaves zero disk residue.
    private func transitionToInMemoryOnlyHistory() {
        clearGeneration &+= 1
        let previousCount = history.count
        var hadDiskBackedEntries = false
        if !history.isEmpty {
            var hydrated: [SnipHistoryEntry] = []
            hydrated.reserveCapacity(history.count)
            var totalBytes = 0
            for entry in history {
                let estimatedFullBytes = entry.hasInMemoryFullImage
                    ? entry.estimatedMemoryBytes
                    : Self.estimatedMemoryBytes(pixelWidth: entry.pixelWidth, pixelHeight: entry.pixelHeight)
                let (projectedBytes, overflow) = totalBytes.addingReportingOverflow(estimatedFullBytes)
                if !hydrated.isEmpty, maxHistoryMemoryBytes > 0, (overflow || projectedBytes > maxHistoryMemoryBytes) {
                    break
                }
                if entry.hasInMemoryFullImage && entry.backingFileURL == nil {
                    hydrated.append(entry)
                    let (next, actualOverflow) = totalBytes.addingReportingOverflow(entry.estimatedMemoryBytes)
                    totalBytes = actualOverflow ? Int.max : next
                } else {
                    hadDiskBackedEntries = true
                    guard let resolvedImage = entry.image else { continue }
                    let inMemoryEntry = SnipHistoryEntry(
                        id: entry.id,
                        timestamp: entry.timestamp,
                        pixelWidth: resolvedImage.width,
                        pixelHeight: resolvedImage.height,
                        thumbnail: entry.thumbnail,
                        fingerprint: entry.fingerprint,
                        scale: entry.scale,
                        screenRect: entry.screenRect,
                        backingFileURL: nil,
                        inMemoryImage: resolvedImage
                    )
                    let (next, actualOverflow) = totalBytes.addingReportingOverflow(inMemoryEntry.estimatedMemoryBytes)
                    if !hydrated.isEmpty, maxHistoryMemoryBytes > 0, (actualOverflow || next > maxHistoryMemoryBytes) {
                        break
                    }
                    hydrated.append(inMemoryEntry)
                    totalBytes = actualOverflow ? Int.max : next
                }
            }
            history = hydrated
            trimHistoryToLimits()
        }
        diskStore?.clearAll()
        if hadDiskBackedEntries || history.count != previousCount {
            onHistoryChanged?()
        }
    }

    /// Persists in-memory entries to disk when switching out of `.clearOnQuit` into a disk-backed policy.
    private func persistUnbackedHistoryEntriesToDisk() {
        guard shouldPersistHistoryToDisk, let diskStore, !history.isEmpty else { return }
        let startGeneration = clearGeneration
        let manifest = currentManifest()
        for entry in history where entry.backingFileURL == nil {
            let onPersistedToDisk: @Sendable (UUID, URL) -> Void = { [weak self] entryID, pngURL in
                Task { @MainActor [weak self] in
                    self?.compactHistoryEntryToDisk(id: entryID, pngURL: pngURL, expectedGeneration: startGeneration)
                }
            }
            diskStore.save(
                entry: entry,
                manifest: manifest,
                preEncodedPNG: nil,
                onPersistedToDisk: onPersistedToDisk
            )
        }
    }

    /// Resolve the current entry by ID so stale popover snapshots cannot bypass retention.
    public func historyImage(for entry: SnipHistoryEntry) -> CGImage? {
        guard let current = history.first(where: { $0.id == entry.id }) else { return nil }
        guard let image = current.image else {
            removeUnavailableEntry(current)
            return nil
        }
        return image
    }

    internal func removeUnavailableEntry(_ entry: SnipHistoryEntry) {
        guard let index = history.firstIndex(where: { $0.id == entry.id }) else { return }
        history.remove(at: index)
        if index == 0 { latestSnipPasteboardChangeCount = nil }
        syncExpirationTimer()
        if shouldPersistHistoryToDisk { diskStore?.saveManifestOnly(currentManifest()) }
        onHistoryChanged?()
    }

    public func clearHistory() {
        clearGeneration &+= 1
        history.removeAll()
        latestSnipPasteboardChangeCount = nil
        syncExpirationTimer()
        diskStore?.clearAll()
        onHistoryChanged?()
    }

    /// A menu refresh must not start an unrelated scan of temporary recording files.
    public func pruneExpiredHistoryIfDue() {
        guard let expirationDeadline else { return }
        let now = nowProvider()
        guard now >= expirationDeadline else { return }
        pruneExpiredHistoryIfNeeded(now: now)
    }

    /// Removes entries at least 24 hours old when `retentionPolicy == .clearAfter24Hours`.
    public func pruneExpiredHistoryIfNeeded(now: Date = Date()) {
        guard retentionPolicy == .clearAfter24Hours else { return }
        let cutoff = now.addingTimeInterval(-Self.retention24HoursInterval)
        let originalCount = history.count
        history.removeAll { $0.timestamp <= cutoff }
        if history.count != originalCount {
            if history.isEmpty {
                latestSnipPasteboardChangeCount = nil
            }
            syncExpirationTimer()
            diskStore?.saveManifestOnly(currentManifest())
            onHistoryChanged?()
        } else {
            syncExpirationTimer()
        }
        onExpiredEntriesPruned?()
    }

    /// Flushes or purges history on application termination according to `retentionPolicy`.
    public func handleApplicationWillTerminate() {
        isTerminating = true
        clockObservers = nil
        stopExpirationTimer()
        if retentionPolicy != .clearOnQuit && retentionPolicy != .disabled {
            (pasteboard as? SystemClipboardPasteboard)?.materializePendingImage()
        }
        if retentionPolicy == .clearOnQuit || retentionPolicy == .disabled {
            clearHistory()
        }
        flushPendingPersistence()
    }

    public func flushPendingPersistence() {
        diskStore?.flush()
    }

    // MARK: - Background 24h Expiration Timer

    internal nonisolated static func expirationTimerTolerance(for interval: TimeInterval) -> TimeInterval {
        guard interval.isFinite, interval >= 1 else { return 0 }
        return min(defaultExpirationTimerTolerance, interval / 6)
    }

    private func syncExpirationTimer() {
        guard !isTerminating, retentionPolicy == .clearAfter24Hours else {
            clockObservers = nil
            stopExpirationTimer()
            return
        }
        // Recording files can still need a wake/clock recheck when snip history is empty.
        if clockObservers == nil { observeClockChanges() }
        guard let earliest = history.lazy.map(\.timestamp).min() else {
            stopExpirationTimer()
            return
        }
        let deadline = earliest.addingTimeInterval(Self.retention24HoursInterval)
        guard expirationDeadline != deadline || expirationTimer?.isValid != true else { return }
        stopExpirationTimer()
        expirationDeadline = deadline
        let delay = max(0.01, min(expirationTimerInterval, deadline.timeIntervalSince(nowProvider())))
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.expirationDeadline == deadline else { return }
                self.handleExpirationClockChange()
            }
        }
        timer.tolerance = Self.expirationTimerTolerance(for: delay)
        expirationTimer = timer
        let boxedTimer = UncheckedSendableBox(timer)
        timerCleanup.registerMainActor { boxedTimer.value.invalidate() }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopExpirationTimer() {
        expirationDeadline = nil
        expirationTimer = nil
        timerCleanup.drain()
    }

    private func observeClockChanges() {
        let observers = TeardownBag()
        let events: [(NotificationCenter, Notification.Name)] = [
            (.default, .NSSystemClockDidChange),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
        ]
        for (center, name) in events {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleExpirationClockChange() }
            }
            let boxed = UncheckedSendableBox(token)
            observers.register { center.removeObserver(boxed.value) }
        }
        clockObservers = observers
    }

    internal func handleExpirationClockChange() {
        guard !isTerminating, retentionPolicy == .clearAfter24Hours else { return }
        stopExpirationTimer()
        pruneExpiredHistoryIfNeeded(now: nowProvider())
    }

    // MARK: - History Trimming & Disk Loading

    private func trimHistoryToLimits(now: Date? = nil) {
        if retentionPolicy == .clearAfter24Hours {
            let cutoff = (now ?? nowProvider()).addingTimeInterval(-Self.retention24HoursInterval)
            history.removeAll { $0.timestamp <= cutoff }
        }
        if history.count > maxHistoryCount {
            history.removeLast(history.count - maxHistoryCount)
        }
        guard maxHistoryMemoryBytes > 0, history.count > 1 else { return }
        var totalBytes = Self.historyCost(history)
        guard totalBytes > maxHistoryMemoryBytes else { return }

        if shouldPersistHistoryToDisk, let newest = history.first, newest.hasInMemoryFullImage {
            // Discarding lightweight disk entries cannot fix a backlog of full-size bitmaps.
            // Bound pending pixels first, keeping the newest snip even when it alone is oversized.
            var bitmapBytes = Self.historyCost(history.filter(\.hasInMemoryFullImage))
            while bitmapBytes > maxHistoryMemoryBytes,
                  let oldest = history.lastIndex(where: \.hasInMemoryFullImage), oldest > 0 {
                let removed = history.remove(at: oldest)
                bitmapBytes -= removed.estimatedMemoryBytes
                totalBytes -= removed.estimatedMemoryBytes
            }
            if !history.dropFirst().contains(where: \.hasInMemoryFullImage) {
                // The newest full bitmap already has a one-item exception. Charge its eventual
                // thumbnail and fingerprint before deciding whether older originals must go.
                let compact = Self.estimatedDiskBackedMemoryBytes(thumbnail: newest.thumbnail)
                totalBytes -= max(0, newest.estimatedMemoryBytes - compact)
            }
        }
        while history.count > 1, totalBytes > maxHistoryMemoryBytes {
            let removed = history.removeLast()
            totalBytes = max(0, totalBytes - removed.estimatedMemoryBytes)
        }
    }

    private static func historyCost(_ entries: [SnipHistoryEntry]) -> Int {
        entries.reduce(0) { running, entry in
            let (total, overflow) = running.addingReportingOverflow(entry.estimatedMemoryBytes)
            return overflow ? Int.max : total
        }
    }

    private func currentManifest() -> [SnipHistoryManifestRecord] {
        history.map { entry in
            SnipHistoryManifestRecord(
                id: entry.id,
                timestamp: entry.timestamp,
                scale: entry.scale,
                screenRect: entry.screenRect,
                pixelWidth: entry.pixelWidth,
                pixelHeight: entry.pixelHeight,
                fingerprint: entry.fingerprint
            )
        }
    }

    private func loadPersistedHistory(from store: SnipHistoryDiskStore) {
        let startGeneration = clearGeneration
        let cutoff = retentionPolicy == .clearAfter24Hours
            ? nowProvider().addingTimeInterval(-Self.retention24HoursInterval) : nil
        store.loadAll(
            maxCount: maxHistoryCount, maxTotalMemoryBytes: maxHistoryMemoryBytes, expiredThrough: cutoff
        ) { [weak self] loaded in
            Task { @MainActor [weak self] in
                store.finishStartup()
                self?.applyLoadedHistory(loaded, expectedGeneration: startGeneration)
            }
        }
    }

    private func applyLoadedHistory(_ loaded: [SnipHistoryEntry], expectedGeneration: UInt64) {
        guard clearGeneration == expectedGeneration,
              shouldPersistHistoryToDisk,
              !loaded.isEmpty
        else { return }
        let existingIDs = Set(history.map(\.id))
        let appended = loaded.filter { !existingIDs.contains($0.id) }
        guard !appended.isEmpty else { return }
        let beforeCount = history.count + appended.count
        history.append(contentsOf: appended)
        trimHistoryToLimits()
        syncExpirationTimer()
        if history.count < beforeCount {
            diskStore?.saveManifestOnly(currentManifest())
        }
        onHistoryChanged?()
    }
}
