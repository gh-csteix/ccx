import AppKit
import CCXCore
import CoreGraphics

extension SmartElementDetector {
    nonisolated private static let excludedSystemOwners: Set<String> = [
        "Window Server",
        "WindowManager",
    ]

    nonisolated private static let menuBarOnlyOwners: Set<String> = [
        "Menubar",
        "MenuBarAgent",
    ]

    nonisolated private static let statusBackdropOwners: Set<String> = [
        "Control Center",
        "SystemUIServer",
    ]

    nonisolated private static let menuBarStripMaxHeight: CGFloat = 44

    /// Pure Z-order window-corner matcher and occlusion checker (front-to-back order in `windows`).
    public nonisolated static func matchingWindowCornerTarget(
        for globalSelectionRect: CGRect,
        in windows: [DetectedWindow],
        edgeTolerance: CGFloat = 1.0,
        occlusionPatchSize: CGFloat = 24
    ) -> WindowCornerTarget? {
        guard !globalSelectionRect.isNull,
              !globalSelectionRect.isInfinite,
              globalSelectionRect.origin.x.isFinite,
              globalSelectionRect.origin.y.isFinite,
              globalSelectionRect.size.width.isFinite,
              globalSelectionRect.size.height.isFinite,
              globalSelectionRect.width >= 8,
              globalSelectionRect.height >= 8
        else { return nil }

        let rect = globalSelectionRect.standardized
        let tol = max(0, edgeTolerance.isFinite ? edgeTolerance : 1.0)

        for (index, candidate) in windows.enumerated() {
            let expanded = candidate.frame.insetBy(dx: -tol, dy: -tol)
            guard expanded.contains(rect) else { continue }

            let matchesLeft = abs(rect.minX - candidate.frame.minX) <= tol
            let matchesRight = abs(rect.maxX - candidate.frame.maxX) <= tol
            let matchesBottom = abs(rect.minY - candidate.frame.minY) <= tol
            let matchesTop = abs(rect.maxY - candidate.frame.maxY) <= tol

            var alignedCorners: WindowCornerSet = []
            if matchesLeft && matchesTop { alignedCorners.insert(.topLeft) }
            if matchesRight && matchesTop { alignedCorners.insert(.topRight) }
            if matchesLeft && matchesBottom { alignedCorners.insert(.bottomLeft) }
            if matchesRight && matchesBottom { alignedCorners.insert(.bottomRight) }

            guard !alignedCorners.isEmpty else {
                // `candidate` fully covers `rect` interior without matching any outer corner, so any
                // lower-Z window behind it is occluded across the entire selection.
                return nil
            }

            let eligible = unoccludedCorners(
                for: rect,
                alignedCorners: alignedCorners,
                targetIndex: index,
                in: windows,
                occlusionPatchSize: occlusionPatchSize
            )
            guard !eligible.isEmpty else { return nil }

            return WindowCornerTarget(
                window: candidate,
                backingWindowFrame: candidate.backingWindowFrame,
                eligibleCorners: eligible,
                isCompositeOverlayCard: !candidate.allowsTier2Refinement && candidate.containerWindowFrame != nil
            )
        }
        return nil
    }

    /// Removes any corner in `alignedCorners` whose corner patch is overlapped by a higher-Z window
    /// (`windows[0..<targetIndex]`), preventing corner cutouts from punching through foreground windows.
    public nonisolated static func unoccludedCorners(
        for globalSelectionRect: CGRect,
        alignedCorners: WindowCornerSet,
        targetIndex: Int,
        in windows: [DetectedWindow],
        occlusionPatchSize: CGFloat = 24
    ) -> WindowCornerSet {
        guard !alignedCorners.isEmpty, targetIndex > 0 else { return alignedCorners }
        let rect = globalSelectionRect.standardized
        let safePatch = occlusionPatchSize.isFinite && occlusionPatchSize > 0 ? occlusionPatchSize : 24
        let patchW = min(safePatch, rect.width * 0.5)
        let patchH = min(safePatch, rect.height * 0.5)
        guard patchW > 0, patchH > 0 else { return alignedCorners }

        let higherWindows = windows[0..<min(targetIndex, windows.count)]

        func isOccluded(_ patch: CGRect) -> Bool {
            for higher in higherWindows {
                let overlap = higher.frame.intersection(patch)
                if !overlap.isNull, overlap.width > 0.5, overlap.height > 0.5 {
                    return true
                }
            }
            return false
        }

        var remaining = alignedCorners
        if remaining.contains(.topLeft) {
            let patch = CGRect(x: rect.minX, y: rect.maxY - patchH, width: patchW, height: patchH)
            if isOccluded(patch) { remaining.remove(.topLeft) }
        }
        if remaining.contains(.topRight) {
            let patch = CGRect(x: rect.maxX - patchW, y: rect.maxY - patchH, width: patchW, height: patchH)
            if isOccluded(patch) { remaining.remove(.topRight) }
        }
        if remaining.contains(.bottomLeft) {
            let patch = CGRect(x: rect.minX, y: rect.minY, width: patchW, height: patchH)
            if isOccluded(patch) { remaining.remove(.bottomLeft) }
        }
        if remaining.contains(.bottomRight) {
            let patch = CGRect(x: rect.maxX - patchW, y: rect.minY, width: patchW, height: patchH)
            if isOccluded(patch) { remaining.remove(.bottomRight) }
        }
        return remaining
    }

    /// Converts raw `CGWindowListCopyWindowInfo` dictionaries into filtered, Z-ordered windows.
    public nonisolated static func parseWindowList(
        _ list: [[String: Any]],
        excludingPID: pid_t? = nil,
        excludingWindowIDs: Set<CGWindowID> = [],
        primaryScreenHeight: CGFloat,
        minimumSize: CGFloat = 8
    ) -> [DetectedWindow] {
        parseWindowList(
            list,
            excludingPID: excludingPID,
            excludingWindowIDs: excludingWindowIDs,
            primaryScreenHeight: primaryScreenHeight,
            minimumSize: minimumSize,
            screenFrames: []
        )
    }

    nonisolated static func parseWindowList(
        _ list: [[String: Any]],
        excludingPID: pid_t? = nil,
        excludingWindowIDs: Set<CGWindowID> = [],
        primaryScreenHeight: CGFloat,
        minimumSize: CGFloat = 8,
        screenFrames: [CGRect]
    ) -> [DetectedWindow] {
        list.compactMap { info -> DetectedWindow? in
            guard let entry = parseWindowEntry(
                info,
                excludingPID: excludingPID,
                excludingWindowIDs: excludingWindowIDs,
                primaryScreenHeight: primaryScreenHeight,
                minimumSize: minimumSize
            ), isAllowedRegularWindow(entry, screenFrames: screenFrames) else {
                return nil
            }
            return entry
        }
    }

    nonisolated static func defaultBundleIdentifier(for pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    nonisolated static func parseWindowSnapshot(
        _ list: [[String: Any]],
        excludingPID: pid_t? = nil,
        excludingWindowIDs: Set<CGWindowID> = [],
        primaryScreenHeight: CGFloat,
        minimumSize: CGFloat = 8,
        screenFrames: [CGRect] = [],
        bundleIdentifierResolver: (pid_t) -> String? = defaultBundleIdentifier(for:)
    ) -> ParsedWindowSnapshot {
        var regular: [DetectedWindow] = []
        var overlays: [OverlayWindowEntry] = []
        var nonShareable: [NonShareableWindowEntry] = []
        var bundleIDCache: [pid_t: String?] = [:]

        func resolvedBundleID(for pid: pid_t) -> String? {
            if let cached = bundleIDCache[pid] {
                return cached
            }
            let resolved = bundleIdentifierResolver(pid)
            bundleIDCache[pid] = resolved
            return resolved
        }

        for info in list {
            guard let raw = parseRawWindowEntry(
                info,
                excludingPID: excludingPID,
                excludingWindowIDs: excludingWindowIDs,
                primaryScreenHeight: primaryScreenHeight,
                minimumSize: minimumSize
            ) else { continue }

            let window = raw.window
            let allowedRegular = isAllowedRegularWindow(window, screenFrames: screenFrames)
            if raw.isCaptureExcluded {
                if allowedRegular {
                    nonShareable.append(NonShareableWindowEntry(
                        ownerPID: window.ownerPID,
                        frame: window.frame,
                        zOrderIndex: regular.count
                    ))
                }
                continue
            }

            let validOverlay = isValidCompositeOverlayGeometryAndLayer(window)
            // Skip bundle ID lookup completely for windows that fail both overlay and regular filters
            // (e.g. Dock, Menubar strips, ScreenSaver, tooltips, desktop layers).
            guard validOverlay || allowedRegular else { continue }

            if isNotificationCenterProcess(
                window,
                bundleIdentifierResolver: resolvedBundleID(for:)
            ) {
                if validOverlay {
                    overlays.append(OverlayWindowEntry(window: window, zOrderIndex: regular.count))
                }
            } else if allowedRegular {
                regular.append(window)
            }
        }

        return ParsedWindowSnapshot(
            windows: regular,
            overlayWindows: overlays,
            nonShareableWindows: nonShareable
        )
    }

    private struct ParsedRawWindowEntry {
        let window: DetectedWindow
        let isCaptureExcluded: Bool
    }

    private enum ParsedSharingState {
        case shareable
        case excluded
        case invalid
    }

    private nonisolated static func parseSharingState(_ info: [String: Any]) -> ParsedSharingState {
        guard let rawValue = info[kCGWindowSharingState as String] as? NSNumber else {
            return .shareable
        }
        guard rawValue.doubleValue.isFinite else {
            return .invalid
        }
        return rawValue.intValue == Int(CGWindowSharingType.none.rawValue) ? .excluded : .shareable
    }

    /// Returns `true` when WindowServer marks a window `kCGWindowSharingNone` (omitted from screen captures)
    /// or supplies an invalid non-finite sharing state.
    nonisolated static func isCaptureExcluded(_ info: [String: Any]) -> Bool {
        parseSharingState(info) != .shareable
    }

    private nonisolated static func parseWindowEntry(
        _ info: [String: Any],
        excludingPID: pid_t?,
        excludingWindowIDs: Set<CGWindowID>,
        primaryScreenHeight: CGFloat,
        minimumSize: CGFloat
    ) -> DetectedWindow? {
        guard let raw = parseRawWindowEntry(
            info,
            excludingPID: excludingPID,
            excludingWindowIDs: excludingWindowIDs,
            primaryScreenHeight: primaryScreenHeight,
            minimumSize: minimumSize
        ), !raw.isCaptureExcluded else {
            return nil
        }
        return raw.window
    }

    private nonisolated static func parseRawWindowEntry(
        _ info: [String: Any],
        excludingPID: pid_t?,
        excludingWindowIDs: Set<CGWindowID>,
        primaryScreenHeight: CGFloat,
        minimumSize: CGFloat
    ) -> ParsedRawWindowEntry? {
        guard
            let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
            let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
            let quartzBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else { return nil }
        let ownerName = info[kCGWindowOwnerName as String] as? String
        if let ownerName, excludedSystemOwners.contains(ownerName) { return nil }
        let windowID = CGWindowID(number)
        if let excludingPID, pid == excludingPID { return nil }
        guard !excludingWindowIDs.contains(windowID) else { return nil }
        if let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
           !alpha.isFinite || alpha <= 0.01 { return nil }
        let sharingState = parseSharingState(info)
        guard sharingState != .invalid else { return nil }
        guard primaryScreenHeight.isFinite,
              minimumSize.isFinite,
              minimumSize >= 0,
              isValidBoundedFrame(quartzBounds),
              quartzBounds.size.width >= minimumSize,
              quartzBounds.size.height >= minimumSize
        else { return nil }
        let frame = CoordinateConverter.quartzToAppKit(quartzBounds, primaryScreenHeight: primaryScreenHeight)
        guard isValidBoundedFrame(frame),
              frame.size.width >= minimumSize,
              frame.size.height >= minimumSize
        else { return nil }
        let window = DetectedWindow(
            windowID: windowID,
            ownerPID: pid,
            ownerName: ownerName,
            layer: layer,
            frame: frame
        )
        return ParsedRawWindowEntry(
            window: window,
            isCaptureExcluded: sharingState == .excluded
        )
    }

    nonisolated static func isAllowedRegularWindow(
        _ window: DetectedWindow,
        screenFrames: [CGRect] = []
    ) -> Bool {
        if let owner = window.ownerName,
           owner == "Notification Center" || excludedSystemOwners.contains(owner) {
            return false
        }
        let layer = window.layer
        let normalLayer = Int(CGWindowLevelForKey(.normalWindow))         // 0
        let utilityLayer = Int(CGWindowLevelForKey(.utilityWindow))       // 19
        let spotlightLayer = 23
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))         // 25
        let popupLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))       // 101

        // Normal, sheets/child windows, floating, modal panel, utility (0...19).
        if (normalLayer...utilityLayer).contains(layer) {
            return true
        }
        // Spotlight and comparable system search/overlay panels (non-Notification Center).
        if layer == spotlightLayer {
            return true
        }
        // Control Center & MenuBarExtra/status popovers (25...26), excluding menu-bar icon strips
        // and full-screen transparent click-catcher backdrops.
        if layer == statusLayer || layer == statusLayer + 1 {
            if let owner = window.ownerName, menuBarOnlyOwners.contains(owner) {
                return false
            }
            if window.frame.height <= menuBarStripMaxHeight {
                return false
            }
            if let owner = window.ownerName,
               statusBackdropOwners.contains(owner),
               screenFrames.contains(where: { screen in
                   window.frame.width >= screen.width - 4 && window.frame.height >= screen.height - 4
               }) {
                return false
            }
            return true
        }
        // Popup menus, kCGOverlayWindowLevel (102), and nested NSMenu submenus (100...105).
        if ((popupLayer - 1)...(popupLayer + 4)).contains(layer) {
            return true
        }
        return false
    }

    private nonisolated static func isNotificationCenterProcess(
        _ window: DetectedWindow,
        bundleIdentifierResolver: (pid_t) -> String?
    ) -> Bool {
        if let owner = window.ownerName {
            if owner == "Notification Center" { return true }
            if excludedSystemOwners.contains(owner) || menuBarOnlyOwners.contains(owner) || owner == "Dock" {
                return false
            }
        }
        return bundleIdentifierResolver(window.ownerPID) == "com.apple.notificationcenterui"
    }

    private nonisolated static func isValidCompositeOverlayGeometryAndLayer(_ window: DetectedWindow) -> Bool {
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
        let mainMenuLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
        let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
        let layer = window.layer

        guard layer >= 0 && layer < screenSaverLayer else { return false }
        if layer == mainMenuLayer { return false }
        if (layer == statusLayer || layer == statusLayer + 1) && window.frame.height <= menuBarStripMaxHeight {
            return false
        }
        return window.frame.width >= minimumCardWidth && window.frame.height >= minimumCardHeight
    }

    /// Returns the front-most window (first in Z-order) containing `point`.
    public nonisolated static func hitTest(_ windows: [DetectedWindow], at point: CGPoint) -> DetectedWindow? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return windows.first { $0.frame.contains(point) }
    }
}
