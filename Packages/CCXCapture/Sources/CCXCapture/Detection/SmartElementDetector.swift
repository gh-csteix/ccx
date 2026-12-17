import AppKit
import ApplicationServices
import CCXCore
import CoreGraphics
import os

/// A visible on-screen window (or extracted composite overlay card) in AppKit global coordinates.
public struct DetectedWindow: Sendable, Equatable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let ownerName: String?
    public let layer: Int
    /// Window bounds in AppKit global coordinates (points, bottom-left origin of the primary screen).
    public let frame: CGRect
    /// Whether Tier 2 Accessibility sub-element refinement may run inside this window.
    public let allowsTier2Refinement: Bool
    /// Full backing `SCWindow` frame in AppKit global coordinates when this entry is an extracted card
    /// inside a larger transparent composite overlay (`nil` when `frame` is the full window frame).
    public let containerWindowFrame: CGRect?

    /// The backing `SCWindow` bounds corresponding to `windowID`.
    public var backingWindowFrame: CGRect { containerWindowFrame ?? frame }

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        ownerName: String?,
        layer: Int,
        frame: CGRect,
        allowsTier2Refinement: Bool = true,
        containerWindowFrame: CGRect? = nil
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.layer = layer
        self.frame = frame
        self.allowsTier2Refinement = allowsTier2Refinement
        self.containerWindowFrame = containerWindowFrame
    }
}

/// Resolved Z-order match linking a selection rectangle to a detected window's unoccluded corners.
public struct WindowCornerTarget: Equatable, Sendable {
    public let window: DetectedWindow
    /// Full backing `SCWindow` frame in AppKit global coordinates.
    public let backingWindowFrame: CGRect
    /// Selection corners aligned with `window.frame` (`<= 1pt`) and unobstructed by higher-Z windows.
    public let eligibleCorners: WindowCornerSet
    /// `true` when `window` is an extracted card inside a larger transparent composite overlay.
    public let isCompositeOverlayCard: Bool
}

/// Composite system overlay (such as Notification Center) tracked alongside its insertion slot
/// in the regular window Z-order.
struct OverlayWindowEntry: Sendable, Equatable {
    let window: DetectedWindow
    let zOrderIndex: Int
}

/// A visible window marked `kCGWindowSharingNone` that WindowServer omits from captures.
/// Tracked only to suppress same-PID Tier 2 AX hit-testing when it physically sits above a
/// shareable window of the same application.
struct NonShareableWindowEntry: Sendable, Equatable {
    let ownerPID: pid_t
    let frame: CGRect
    let zOrderIndex: Int
}

struct ParsedWindowSnapshot: Sendable, Equatable {
    let windows: [DetectedWindow]
    let overlayWindows: [OverlayWindowEntry]
    let nonShareableWindows: [NonShareableWindowEntry]
}

struct OverlayExtractionResult: Sendable, Equatable {
    let cards: [CGRect]
    /// `true` when AX responded cleanly without timeouts/cancellation and confirmed zero cards,
    /// so live Tier 2 fallback should not repeatedly probe this empty overlay on every mouse move.
    let confirmedEmpty: Bool
}

struct AXNodeSnapshot: Sendable, Equatable {
    let pid: pid_t
    let role: String?
    let subrole: String?
    let identifier: String?
    let roleDescription: String?
    let frame: CGRect
    let children: [AXNodeSnapshot]
}

struct AXAncestorInfo: Sendable, Equatable {
    let pid: pid_t
    let role: String?
    let subrole: String?
    let identifier: String?
    let roleDescription: String?
    let frame: CGRect
}

/// Smart window / UI element detection for snip hover highlighting.
///
/// - Tier 1 (instant, synchronous): a Z-ordered `CGWindowListCopyWindowInfo` snapshot taken once
///   per session, augmented by pre-captured Notification Center card bounds and hit-tested on every mouse move.
/// - Tier 2 (async, non-blocking): when Accessibility is trusted, `AXUIElementCopyElementAtPosition`
///   runs on a dedicated throttled background queue with a short messaging timeout. Results are
///   delivered back to the main actor; the caller keeps showing the Tier 1 rect until then.
@MainActor
public final class SmartElementDetector {
    /// Core window layers treated as user content (normal, floating, modal panel, utility, popup menu).
    /// Additional semantic ranges (sheets/child windows `0...19`, Spotlight `23`, non-strip status
    /// popovers `25...26`, nested submenus `100...105`) are accepted by `isAllowedRegularWindow`.
    public nonisolated static let allowedLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.normalWindow)),
        Int(CGWindowLevelForKey(.floatingWindow)),
        Int(CGWindowLevelForKey(.modalPanelWindow)),
        Int(CGWindowLevelForKey(.utilityWindow)),
        Int(CGWindowLevelForKey(.popUpMenuWindow)),
    ]

    nonisolated private static let ignoredTier2ChromeRoles: Set<String> = [
        "AXScrollBar",
        "AXValueIndicator",
        "AXSplitter",
        "AXGrowArea",
        "AXRuler",
        "AXRulerMarker",
    ]

    nonisolated private static let leafPromotableRoles: Set<String> = [
        "AXStaticText",
        "AXImage",
    ]

    nonisolated private static let interactiveControlRoles: Set<String> = [
        "AXButton",
        "AXMenuItem",
        "AXMenuBarItem",
        "AXRadioButton",
        "AXPopUpButton",
        "AXCheckBox",
        "AXCell",
        "AXRow",
        "AXTabButton",
        "AXDisclosureTriangle",
        "AXLink",
    ]

    nonisolated private static let semanticContainerRoles: Set<String> = [
        "AXButton",
        "AXMenuItem",
        "AXMenuBarItem",
        "AXRadioButton",
        "AXPopUpButton",
        "AXCheckBox",
        "AXCell",
        "AXRow",
        "AXTabButton",
        "AXGroup",
        "AXToolbar",
        "AXTabGroup",
        "AXList",
        "AXWebArea",
        "AXTextArea",
        "AXTextField",
        "AXOutline",
        "AXLink",
    ]

    nonisolated static let minimumCardWidth: CGFloat = 80
    nonisolated static let minimumCardHeight: CGFloat = 40
    nonisolated private static let tinyLeafPromotionThreshold: CGFloat = 18
    nonisolated static let maxCoordinateMagnitude: CGFloat = 1_000_000

    /// Front-to-back visible windows (and extracted overlay cards) for the current session.
    public private(set) var windows: [DetectedWindow] = []
    private var regularWindows: [DetectedWindow] = []
    private var regularWindowIndexByID: [CGWindowID: Int] = [:]
    private var pendingOverlayWindows: [OverlayWindowEntry] = []
    private var inFlightOverlayWindows: [OverlayWindowEntry] = []
    private var inFlightOverlayGeneration: UInt64 = 0
    private(set) var fallbackOverlayWindows: [OverlayWindowEntry] = []
    private var nonShareableWindows: [NonShareableWindowEntry] = []

    private let excludedPID: pid_t?
    private let excludedWindowIDs: Set<CGWindowID>
    private let ownPID: pid_t = ProcessInfo.processInfo.processIdentifier
    private let axWorker: AXQueryWorker?
    private(set) var cachedPrimaryScreenHeight: CGFloat = 0
    private var snapshotGeneration: UInt64 = 0

    /// - Parameters:
    ///   - excludingPID: optional process ID to exclude from Tier 1 detection (`nil` includes all visible windows, including CCX's).
    ///   - excludingWindowIDs: specific window IDs to exclude from Tier 1 detection.
    ///   - enableAccessibility: when `true` and the process is AX-trusted, Tier 2 detection is enabled.
    public convenience init(
        excludingPID: pid_t? = nil,
        excludingWindowIDs: Set<CGWindowID> = [],
        enableAccessibility: Bool = true
    ) {
        self.init(
            excludingPID: excludingPID,
            excludingWindowIDs: excludingWindowIDs,
            enableAccessibility: enableAccessibility,
            forceAccessibilityForTesting: false
        )
    }

    init(
        excludingPID: pid_t? = nil,
        excludingWindowIDs: Set<CGWindowID> = [],
        enableAccessibility: Bool = true,
        forceAccessibilityForTesting: Bool = false,
        customAXWorker: AXQueryWorker? = nil
    ) {
        self.excludedPID = excludingPID
        self.excludedWindowIDs = excludingWindowIDs
        // Tier 2 AX always skips querying CCX's own PID because SnipOverlayPanel covers the screen while hovering.
        if let customAXWorker {
            self.axWorker = customAXWorker
        } else {
            let axActive = enableAccessibility && (forceAccessibilityForTesting || AXIsProcessTrusted())
            self.axWorker = axActive ? AXQueryWorker(excludedPID: ownPID) : nil
        }
    }

    public var isAccessibilityEnabled: Bool { axWorker != nil }

    // MARK: - Tier 1 Session Snapshot

    /// Re-reads the on-screen window list (call once when a snip session starts, before showing overlays).
    public func refreshWindowList() {
        refreshWindowList(screenFrames: NSScreen.screens.map(\.frame))
    }

    /// Re-reads the on-screen window list using a pre-captured `NSScreen` frame snapshot
    /// so window coordinates align exactly with `ScreenSnapshotEngine`.
    func refreshWindowList(screenFrames: [CGRect]) {
        snapshotGeneration &+= 1
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let raw = (CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]) ?? []
        let primaryHeight = CoordinateConverter.primaryScreenHeight(screens: screenFrames)
        cachedPrimaryScreenHeight = primaryHeight
        var runningBundleIDs: [pid_t: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bundleID = app.bundleIdentifier {
                runningBundleIDs[app.processIdentifier] = bundleID
            }
        }
        let parsed = Self.parseWindowSnapshot(
            raw,
            excludingPID: excludedPID,
            excludingWindowIDs: excludedWindowIDs,
            primaryScreenHeight: primaryHeight,
            screenFrames: screenFrames,
            bundleIdentifierResolver: { pid in
                runningBundleIDs[pid] ?? Self.defaultBundleIdentifier(for: pid)
            }
        )
        regularWindows = parsed.windows
        rebuildRegularWindowIndex()
        windows = parsed.windows
        pendingOverlayWindows = parsed.overlayWindows
        inFlightOverlayWindows = []
        inFlightOverlayGeneration = 0
        fallbackOverlayWindows = []
        nonShareableWindows = parsed.nonShareableWindows
    }

    private func rebuildRegularWindowIndex() {
        regularWindowIndexByID.removeAll(keepingCapacity: true)
        regularWindowIndexByID.reserveCapacity(regularWindows.count)
        for (index, window) in regularWindows.enumerated() where regularWindowIndexByID[window.windowID] == nil {
            regularWindowIndexByID[window.windowID] = index
        }
    }

    private struct OverlayPrepWaitState: Sendable {
        var continuation: CheckedContinuation<[CGWindowID: OverlayExtractionResult]?, Never>?
        var isResolved = false
    }

    /// Pre-captures individual cards from composite system overlays (such as Notification Center)
    /// before snip overlays are presented, without blocking normal snips when no overlay is open.
    public func prepareOverlayElements() async {
        await prepareOverlayElements(customExtractor: nil)
    }

    internal func prepareOverlayElements(
        customExtractor: (@Sendable ([OverlayWindowEntry], @Sendable () -> Bool) -> [CGWindowID: OverlayExtractionResult])?
    ) async {
        guard !pendingOverlayWindows.isEmpty else { return }
        let generation = snapshotGeneration
        let overlays = pendingOverlayWindows
        pendingOverlayWindows = []
        inFlightOverlayWindows = overlays
        inFlightOverlayGeneration = generation

        let primaryHeight = cachedPrimaryScreenHeight > 0
            ? cachedPrimaryScreenHeight
            : CoordinateConverter.primaryScreenHeight(screens: NSScreen.screens.map(\.frame))
        let isRightToLeft = NSApp?.userInterfaceLayoutDirection == .rightToLeft

        let extractionsByWindowID: [CGWindowID: OverlayExtractionResult]
        if isAccessibilityEnabled || customExtractor != nil {
            let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
            let waitState = OSAllocatedUnfairLock(initialState: OverlayPrepWaitState())

            @Sendable func resolve(_ result: [CGWindowID: OverlayExtractionResult]?) {
                let continuation = waitState.withLock { state -> CheckedContinuation<[CGWindowID: OverlayExtractionResult]?, Never>? in
                    guard !state.isResolved else { return nil }
                    state.isResolved = true
                    let cont = state.continuation
                    state.continuation = nil
                    return cont
                }
                continuation?.resume(returning: result)
            }

            let extracted: [CGWindowID: OverlayExtractionResult]?
            if Task.isCancelled {
                cancelledFlag.withLock { $0 = true }
                extracted = nil
            } else {
                extracted = await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let alreadyResolved = waitState.withLock { state -> Bool in
                            guard !state.isResolved else { return true }
                            state.continuation = continuation
                            return false
                        }
                        if alreadyResolved {
                            continuation.resume(returning: nil)
                            return
                        }
                        DispatchQueue.global(qos: .userInitiated).async {
                            let isCancelled: @Sendable () -> Bool = { cancelledFlag.withLock { $0 } }
                            let result: [CGWindowID: OverlayExtractionResult]
                            if let customExtractor {
                                result = customExtractor(overlays, isCancelled)
                            } else {
                                result = AXOverlayCardExtractor.extractCards(
                                    for: overlays,
                                    primaryScreenHeight: primaryHeight,
                                    isRightToLeft: isRightToLeft,
                                    isCancelled: isCancelled
                                )
                            }
                            resolve(result)
                        }
                    }
                } onCancel: {
                    cancelledFlag.withLock { $0 = true }
                    resolve(nil)
                }
            }
            extractionsByWindowID = extracted ?? [:]
        } else {
            extractionsByWindowID = [:]
        }

        guard generation == snapshotGeneration,
              !inFlightOverlayWindows.isEmpty,
              inFlightOverlayGeneration == generation
        else { return }
        inFlightOverlayWindows = []
        applyOverlayExtractions(overlays: overlays, extractionsByWindowID: extractionsByWindowID)
    }

    /// Synchronously merges any in-flight or pending overlays as fallback overlays/compact banners
    /// if pre-capture timed out before snip launch, so Notification Center detection is never lost.
    func finalizePendingOverlayFallbackIfNeeded() {
        if !inFlightOverlayWindows.isEmpty && inFlightOverlayGeneration == snapshotGeneration {
            let overlays = inFlightOverlayWindows
            inFlightOverlayWindows = []
            applyOverlayExtractions(overlays: overlays, extractionsByWindowID: [:])
        } else if !pendingOverlayWindows.isEmpty {
            let overlays = pendingOverlayWindows
            pendingOverlayWindows = []
            applyOverlayExtractions(overlays: overlays, extractionsByWindowID: [:])
        }
    }

    private func applyOverlayExtractions(
        overlays: [OverlayWindowEntry],
        extractionsByWindowID: [CGWindowID: OverlayExtractionResult]
    ) {
        var cardsByWindowID: [CGWindowID: [CGRect]] = [:]
        var confirmedEmptyIDs: Set<CGWindowID> = []
        for (windowID, result) in extractionsByWindowID {
            if !result.cards.isEmpty {
                cardsByWindowID[windowID] = result.cards
            } else if result.confirmedEmpty {
                confirmedEmptyIDs.insert(windowID)
            }
        }

        let merged = Self.mergingOverlayCards(
            regularWindows: regularWindows,
            overlays: overlays,
            cardsByWindowID: cardsByWindowID,
            confirmedEmptyWindowIDs: confirmedEmptyIDs
        )
        windows = merged.windows
        fallbackOverlayWindows = merged.fallbackOverlays
    }

    /// The front-most window or card containing `globalPoint` (AppKit global coordinates).
    public func windowRect(at globalPoint: CGPoint) -> CGRect? {
        Self.hitTest(windows, at: globalPoint)?.frame
    }

    /// The front-most `DetectedWindow` (with Z-order metadata) containing `globalPoint`.
    public func window(at globalPoint: CGPoint) -> DetectedWindow? {
        Self.hitTest(windows, at: globalPoint)
    }

    /// Resolves the front-most detected window whose outer edges align with at least one corner of
    /// `globalSelectionRect` (`<= edgeTolerance` points), excluding any corners occluded by a higher-Z window.
    public func matchingWindowCornerTarget(
        for globalSelectionRect: CGRect,
        edgeTolerance: CGFloat = 1.0,
        occlusionPatchSize: CGFloat = 24
    ) -> WindowCornerTarget? {
        Self.matchingWindowCornerTarget(
            for: globalSelectionRect,
            in: windows,
            edgeTolerance: edgeTolerance,
            occlusionPatchSize: occlusionPatchSize
        )
    }

    /// Single-pass Tier 1 + Tier 2 eligibility lookup for 120 Hz hover tracking.
    func hoverLookup(at globalPoint: CGPoint) -> (windowRect: CGRect?, shouldQueryAX: Bool) {
        let hit = Self.hitTest(windows, at: globalPoint)
        guard axWorker != nil else {
            return (hit?.frame, false)
        }
        let (target, overlay) = resolveTier2Targets(at: globalPoint, precomputedHit: hit)
        return (hit?.frame, target != nil || overlay != nil)
    }

    /// Returns whether Tier 2 AX element refinement should run at `globalPoint`.
    public func shouldRequestElementRect(at globalPoint: CGPoint) -> Bool {
        guard axWorker != nil else { return false }
        let (target, overlay) = resolveTier2Targets(at: globalPoint, precomputedHit: Self.hitTest(windows, at: globalPoint))
        return target != nil || overlay != nil
    }

    func setDetectedStateForTesting(
        regularWindows: [DetectedWindow],
        windows: [DetectedWindow],
        fallbackOverlayWindows: [OverlayWindowEntry],
        pendingOverlayWindows: [OverlayWindowEntry] = [],
        nonShareableWindows: [NonShareableWindowEntry] = []
    ) {
        snapshotGeneration &+= 1
        self.regularWindows = regularWindows
        rebuildRegularWindowIndex()
        self.windows = windows
        self.fallbackOverlayWindows = fallbackOverlayWindows
        self.pendingOverlayWindows = pendingOverlayWindows
        self.nonShareableWindows = nonShareableWindows
        self.inFlightOverlayWindows = []
        self.inFlightOverlayGeneration = 0
    }

    private func resolveTier2Targets(
        at globalPoint: CGPoint,
        precomputedHit: DetectedWindow?
    ) -> (targetWindow: DetectedWindow?, overlayFallback: OverlayWindowEntry?) {
        let hit = precomputedHit
        if let hit, !hit.allowsTier2Refinement {
            return (nil, nil)
        }

        let regularHitIndex = hit.flatMap { regularWindowIndexByID[$0.windowID] }

        let overlayFallback: OverlayWindowEntry?
        if fallbackOverlayWindows.isEmpty {
            overlayFallback = nil
        } else {
            overlayFallback = fallbackOverlayWindows.first { entry in
                guard entry.window.frame.contains(globalPoint) else { return false }
                if let regularHitIndex {
                    return entry.zOrderIndex <= regularHitIndex
                }
                return true
            }
        }

        let isShadowedByHiddenSamePIDWindow: Bool
        if let hit, let regularHitIndex, !nonShareableWindows.isEmpty {
            isShadowedByHiddenSamePIDWindow = nonShareableWindows.contains { hidden in
                hidden.ownerPID == hit.ownerPID
                    && hidden.zOrderIndex <= regularHitIndex
                    && hidden.frame.contains(globalPoint)
            }
        } else {
            isShadowedByHiddenSamePIDWindow = false
        }

        let regularTarget: DetectedWindow?
        if let hit, hit.allowsTier2Refinement, hit.ownerPID != ownPID, !isShadowedByHiddenSamePIDWindow {
            regularTarget = hit
        } else {
            regularTarget = nil
        }

        return (regularTarget, overlayFallback)
    }

    // MARK: - Tier 2 Accessibility Refinement

    /// Requests the accessibility element frame under `globalPoint` (AppKit global coordinates).
    ///
    /// Backward-compatible wrapper discarding whether the match came from a composite overlay.
    public func requestElementRect(
        at globalPoint: CGPoint,
        completion: @escaping @MainActor @Sendable (CGRect?, CGPoint) -> Void
    ) {
        requestElementRect(at: globalPoint) { rect, point, _ in
            completion(rect, point)
        }
    }

    /// Requests the accessibility element frame under `globalPoint` (AppKit global coordinates).
    ///
    /// Requests are coalesced (latest point wins) and throttled to ~30 Hz on a background queue.
    /// `completion` runs on the main actor with the refined rect, the point it was computed for,
    /// and whether the rect came from a composite system overlay fallback probe.
    public func requestElementRect(
        at globalPoint: CGPoint,
        completion: @escaping @MainActor @Sendable (CGRect?, CGPoint, Bool) -> Void
    ) {
        guard let axWorker,
              globalPoint.x.isFinite, globalPoint.y.isFinite,
              abs(globalPoint.x) <= Self.maxCoordinateMagnitude,
              abs(globalPoint.y) <= Self.maxCoordinateMagnitude
        else { return }

        let (targetWindow, overlayFallback) = resolveTier2Targets(
            at: globalPoint,
            precomputedHit: Self.hitTest(windows, at: globalPoint)
        )
        guard targetWindow != nil || overlayFallback != nil else {
            axWorker.cancelPending()
            return
        }

        let primaryHeight = cachedPrimaryScreenHeight > 0
            ? cachedPrimaryScreenHeight
            : CoordinateConverter.primaryScreenHeight(screens: NSScreen.screens.map(\.frame))

        axWorker.enqueue(
            AXQueryWorker.Request(
                point: globalPoint,
                primaryScreenHeight: primaryHeight,
                targetWindow: targetWindow.map {
                    AXQueryWorker.WindowTarget(windowID: $0.windowID, pid: $0.ownerPID, containerFrame: $0.frame)
                },
                overlayFallback: overlayFallback.map {
                    AXQueryWorker.WindowTarget(windowID: $0.window.windowID, pid: $0.window.ownerPID, containerFrame: $0.window.frame)
                }
            ),
            completion: completion
        )
    }

    /// Drops any queued AX query (call when the session ends or hover leaves Tier-2 targets).
    public func cancelPendingRequests() {
        axWorker?.cancelPending()
    }

    /// Whether an AX element rect is a plausible refinement of the Tier 1 window rect.
    public nonisolated static func isPlausibleElementRect(
        _ rect: CGRect,
        containing point: CGPoint,
        within container: CGRect?,
        minimumSize: CGFloat = 4
    ) -> Bool {
        guard point.x.isFinite,
              point.y.isFinite,
              minimumSize.isFinite,
              minimumSize > 0,
              isValidBoundedFrame(rect),
              rect.size.width >= minimumSize,
              rect.size.height >= minimumSize,
              rect.insetBy(dx: -1, dy: -1).contains(point)
        else {
            return false
        }
        if let container {
            guard isValidBoundedFrame(container) else { return false }
            return container.insetBy(dx: -2, dy: -2).contains(rect)
        }
        return true
    }

    /// Selects and clips a semantically meaningful Tier 2 element rect from a leaf-to-root AX chain.
    ///
    /// - Skips chrome roles (`AXScrollBar`, `AXValueIndicator`, `AXSplitter`, `AXGrowArea`, etc.).
    /// - Promotes `AXStaticText` / `AXImage` inside interactive controls (buttons, menu items, cells)
    ///   and tiny leaves (`< 18x18`) up 1-2 semantic parents to reduce leaf jitter.
    /// - Clips scroll-overflowing rects against enclosing `AXScrollArea` bounds and `containerFrame`.
    /// - Rejects near-full-window rects so Tier 1 handles window-sized highlights cleanly.
    nonisolated static func selectRefinedElementRect(
        from chain: [AXAncestorInfo],
        at point: CGPoint,
        containerFrame: CGRect
    ) -> CGRect? {
        guard !chain.isEmpty,
              point.x.isFinite,
              point.y.isFinite,
              isValidBoundedFrame(containerFrame)
        else { return nil }

        // Compute effective clip bounds by intersecting containerFrame with any enclosing AXScrollArea
        // that contains the cursor.
        var clipBounds = containerFrame
        for item in chain where item.role == "AXScrollArea" {
            let f = item.frame
            guard isValidPositiveFrame(f) else { continue }
            let narrowed = clipBounds.intersection(f)
            if !narrowed.isNull,
               narrowed.width >= 8,
               narrowed.height >= 8,
               narrowed.insetBy(dx: -1, dy: -1).contains(point) {
                clipBounds = narrowed
            }
        }

        func clippedAndValid(_ raw: CGRect, minSize: CGFloat = 8) -> CGRect? {
            guard isValidPositiveFrame(raw) else { return nil }
            let clipped = raw.intersection(clipBounds)
            guard !clipped.isNull,
                  isPlausibleElementRect(clipped, containing: point, within: containerFrame, minimumSize: minSize)
            else { return nil }
            return clipped
        }

        func isNearFullWindow(_ rect: CGRect) -> Bool {
            framesNearlyMatch(rect, containerFrame, tolerance: 4)
        }

        // Find the first non-chrome, non-window/application leaf element with a valid clipped frame.
        guard let leafIndex = chain.firstIndex(where: { item in
            if let role = item.role {
                if ignoredTier2ChromeRoles.contains(role) || role == "AXWindow" || role == "AXApplication" {
                    return false
                }
            }
            return clippedAndValid(item.frame, minSize: 4) != nil
        }) else {
            return nil
        }

        let leaf = chain[leafIndex]
        guard var selected = clippedAndValid(leaf.frame, minSize: 4) else { return nil }

        let maxPromoteIndex = min(chain.count - 1, leafIndex + 2)
        if leafIndex < maxPromoteIndex {
            // 1. Promote static text / icon leaves directly inside interactive controls.
            if let leafRole = leaf.role, leafPromotableRoles.contains(leafRole) {
                for idx in (leafIndex + 1)...maxPromoteIndex {
                    let parent = chain[idx]
                    guard let parentRole = parent.role, interactiveControlRoles.contains(parentRole) else { continue }
                    if let parentClipped = clippedAndValid(parent.frame, minSize: 8), !isNearFullWindow(parentClipped) {
                        selected = parentClipped
                        break
                    }
                }
            }

            // 2. Promote tiny leaves (< 18x18) up 1-2 semantic containers.
            if selected.width < tinyLeafPromotionThreshold || selected.height < tinyLeafPromotionThreshold {
                for idx in (leafIndex + 1)...maxPromoteIndex {
                    let parent = chain[idx]
                    guard let parentRole = parent.role, semanticContainerRoles.contains(parentRole) else { continue }
                    if let parentClipped = clippedAndValid(parent.frame, minSize: tinyLeafPromotionThreshold),
                       !isNearFullWindow(parentClipped) {
                        selected = parentClipped
                        break
                    }
                }
            }
        }

        guard isPlausibleElementRect(selected, containing: point, within: containerFrame, minimumSize: 8),
              !isNearFullWindow(selected)
        else {
            return nil
        }
        return selected
    }

    nonisolated static func isValidPositiveFrame(_ rect: CGRect) -> Bool {
        isValidBoundedFrame(rect)
    }

    nonisolated static func isValidBoundedFrame(_ rect: CGRect) -> Bool {
        !rect.isNull &&
            !rect.isInfinite &&
            rect.origin.x.isFinite &&
            rect.origin.y.isFinite &&
            rect.size.width.isFinite &&
            rect.size.height.isFinite &&
            rect.size.width > 0 &&
            rect.size.height > 0 &&
            rect.maxX.isFinite &&
            rect.maxY.isFinite &&
            abs(rect.origin.x) <= maxCoordinateMagnitude &&
            abs(rect.origin.y) <= maxCoordinateMagnitude &&
            rect.size.width <= maxCoordinateMagnitude &&
            rect.size.height <= maxCoordinateMagnitude
    }
}
