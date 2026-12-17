import AppKit
import ApplicationServices
import CCXCore

/// Routes trackpad pinch-to-zoom (`.magnify`) gestures to the topmost unobstructed floating
/// `PinPanel` under the cursor, even when CCX is a background `.accessory` app or another window
/// is key.
///
/// Lifecycle & privacy guarantees:
/// - **Zero idle cost**: No event taps or AppKit event monitors exist while `isActive` is `false`
///   (e.g., when no visible non-click-through pins exist).
/// - **Two-tier routing**:
///   1. When Accessibility trust is granted (`AXIsProcessTrusted()`), installs an optional session
///      `CGEventTap` for gesture/magnify events so pinches over an unobstructed CCX pin are
///      consumed (`nil`) and never zoom the underlying app (browser, IDE, chat client).
///   2. Always installs zero-permission AppKit global + local `.magnify` monitors so background
///      and multi-pin pinch-to-zoom still works without Accessibility, and automatically upgrades
///      to include the `CGEventTap` once Accessibility is granted.
@MainActor
final class PinMagnifyGestureRouter {
    struct EventSignature: Equatable {
        let timestamp: TimeInterval
        let phaseRawValue: UInt
        let magnification: CGFloat
    }

    private struct RoutedEventRecord {
        let signature: EventSignature
        let wasHandled: Bool
    }

    @MainActor
    private final class TapContext {
        weak var router: PinMagnifyGestureRouter?
        var machPort: CFMachPort?
    }

    private static let staleSessionTimeout: TimeInterval = 1.5
    private static let tapEventMask: CGEventMask =
        (1 << CGEventMask(NSEvent.EventType.gesture.rawValue))
        | (1 << CGEventMask(NSEvent.EventType.magnify.rawValue))

    var panelsProvider: () -> [PinPanel] = { [] }

    private let topmostWindowNumberProvider: (CGPoint) -> Int
    private let mouseLocationProvider: () -> CGPoint
    private let accessibilityTrustedProvider: () -> Bool
    private let uptimeProvider: () -> TimeInterval
    private let installSystemHooks: Bool

    private let teardownBag = TeardownBag()
    private let tapTeardownBag = TeardownBag()

    private(set) var isActive = false
    private(set) var hasEventTap = false
    private(set) var hasGlobalMonitor = false
    private(set) var hasLocalMonitor = false

    private weak var lockedPanel: PinPanel?
    private var lastSessionActivityUptime: TimeInterval = 0
    private var lastRoutedRecord: RoutedEventRecord?

    init(
        topmostWindowNumberProvider: @escaping (CGPoint) -> Int = { point in
            NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        },
        mouseLocationProvider: @escaping () -> CGPoint = { NSEvent.mouseLocation },
        accessibilityTrustedProvider: @escaping () -> Bool = { AXIsProcessTrusted() },
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        installSystemHooks: Bool = true
    ) {
        self.topmostWindowNumberProvider = topmostWindowNumberProvider
        self.mouseLocationProvider = mouseLocationProvider
        self.accessibilityTrustedProvider = accessibilityTrustedProvider
        self.uptimeProvider = uptimeProvider
        self.installSystemHooks = installSystemHooks
    }

    /// Activates or tears down all gesture listeners. Idempotent; automatically upgrades to a
    /// swallowing `CGEventTap` if Accessibility trust became available after initial activation.
    func setActive(_ active: Bool) {
        if !active {
            guard isActive || hasEventTap || hasGlobalMonitor || hasLocalMonitor || lockedPanel != nil else {
                return
            }
            isActive = false
            resetSession()
            tapTeardownBag.drain()
            teardownBag.drain()
            hasEventTap = false
            hasGlobalMonitor = false
            hasLocalMonitor = false
            return
        }

        if !isActive {
            isActive = true
            if installSystemHooks {
                installAppKitMonitors()
            } else {
                hasGlobalMonitor = true
                hasLocalMonitor = true
            }
        }

        if !hasEventTap, accessibilityTrustedProvider() {
            if installSystemHooks {
                installEventTap()
            } else {
                hasEventTap = true
            }
        }
    }

    /// Releases any active pinch lock if it targets `panel` (e.g. on close, hide, or click-through).
    func releaseSessionIfNeeded(for panel: PinPanel? = nil) {
        if let panel {
            if lockedPanel === panel {
                resetSession()
            }
        } else {
            resetSession()
        }
    }

    internal var lockedPanelForTesting: PinPanel? { lockedPanel }

    internal func lockPanelForTesting(_ panel: PinPanel) {
        lockedPanel = panel
        lastSessionActivityUptime = uptimeProvider()
    }

    // MARK: - Routing State Machine

    @discardableResult
    func routeMagnify(
        phase: NSEvent.Phase,
        magnification: CGFloat,
        timestamp: TimeInterval,
        location: CGPoint,
        panels: [PinPanel]
    ) -> Bool {
        guard magnification.isFinite else { return false }

        let signature = EventSignature(
            timestamp: timestamp,
            phaseRawValue: phase.rawValue,
            magnification: magnification
        )
        if timestamp > 0, let last = lastRoutedRecord, last.signature == signature {
            return last.wasHandled
        }

        let handled = performRoute(
            phase: phase,
            magnification: magnification,
            timestamp: timestamp,
            location: location,
            panels: panels
        )
        if timestamp > 0 {
            lastRoutedRecord = RoutedEventRecord(signature: signature, wasHandled: handled)
        }
        return handled
    }

    private func performRoute(
        phase: NSEvent.Phase,
        magnification: CGFloat,
        timestamp: TimeInterval,
        location: CGPoint,
        panels: [PinPanel]
    ) -> Bool {
        let now = uptimeProvider()

        // Drop a stale lock if the OS skipped `.ended`/`.cancelled` (e.g. Space switch or sleep).
        if lockedPanel != nil,
           lastSessionActivityUptime > 0,
           now - lastSessionActivityUptime > Self.staleSessionTimeout {
            resetSession()
        }

        // Validate that any existing lock still refers to an active, interactive, visible pin.
        if let locked = lockedPanel {
            let stillEligible = panels.contains(where: { $0 === locked }) && Self.isEligiblePanel(locked)
            if !stillEligible {
                locked.resetMagnifySession()
                resetSession()
            }
        }

        // Never start or lock on a zero-delta `.mayBegin` pre-gesture frame; two-finger scrolling
        // can emit `.mayBegin` before the trackpad resolves whether the user is scrolling or pinching.
        if phase == .mayBegin && magnification == 0 {
            return false
        }

        // Release on `.ended` / `.cancelled`, swallowing only if we owned the active gesture.
        if phase.contains(.ended) || phase.contains(.cancelled) {
            guard let locked = lockedPanel else { return false }
            locked.handleMagnify(
                phase: phase,
                magnification: magnification,
                timestamp: timestamp,
                screenLocation: location
            )
            resetSession()
            return true
        }

        // A new `.began` always re-runs hit-testing so a fresh pinch targets the current hovered pin.
        if phase.contains(.began), lockedPanel != nil {
            lockedPanel?.resetMagnifySession()
            resetSession()
        }

        // Continue an already-locked gesture even if the pin shrunk or clamped away from the cursor.
        if let locked = lockedPanel {
            lastSessionActivityUptime = now
            locked.handleMagnify(
                phase: phase,
                magnification: magnification,
                timestamp: timestamp,
                screenLocation: location
            )
            return true
        }

        // Fast in-memory bounding-box rejection avoids WindowServer IPC when pinching over other apps.
        guard location.x.isFinite, location.y.isFinite else { return false }
        let hitCandidates = panels.filter { Self.isEligiblePanel($0) && $0.frame.contains(location) }
        guard !hitCandidates.isEmpty else { return false }

        let topmostWindowNumber = topmostWindowNumberProvider(location)
        guard let target = hitCandidates.first(where: { $0.windowNumber == topmostWindowNumber }) else {
            return false
        }

        if !phase.isEmpty {
            lockedPanel = target
            lastSessionActivityUptime = now
        }
        target.handleMagnify(
            phase: phase,
            magnification: magnification,
            timestamp: timestamp,
            screenLocation: location
        )
        return true
    }

    private static func isEligiblePanel(_ panel: PinPanel) -> Bool {
        !panel.didClose
            && panel.isVisible
            && !panel.state.isClickThrough
            && !panel.state.isThumbnail
    }

    private func resetSession() {
        lockedPanel = nil
        lastSessionActivityUptime = 0
    }

    private func handleSystemMagnify(
        phase: NSEvent.Phase,
        magnification: CGFloat,
        timestamp: TimeInterval
    ) -> Bool {
        guard isActive else { return false }
        let handled = routeMagnify(
            phase: phase,
            magnification: magnification,
            timestamp: timestamp,
            location: mouseLocationProvider(),
            panels: panelsProvider()
        )
        if handled, !hasEventTap, accessibilityTrustedProvider() {
            if installSystemHooks {
                installEventTap()
            } else {
                hasEventTap = true
            }
        }
        return handled
    }

    // MARK: - System Event Monitors & Optional CGEventTap

    private func installAppKitMonitors() {
        if let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .magnify, handler: { [weak self] event in
            guard event.type == .magnify else { return }
            let phase = event.phase
            let magnification = event.magnification
            let timestamp = event.timestamp
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self?.handleSystemMagnify(
                        phase: phase,
                        magnification: magnification,
                        timestamp: timestamp
                    )
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        _ = self?.handleSystemMagnify(
                            phase: phase,
                            magnification: magnification,
                            timestamp: timestamp
                        )
                    }
                }
            }
        }) {
            hasGlobalMonitor = true
            let box = UncheckedSendableBox(globalMonitor)
            teardownBag.registerMainActor {
                NSEvent.removeMonitor(box.value)
            }
        }

        if let localMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify, handler: { [weak self] event in
            guard event.type == .magnify else { return event }
            let phase = event.phase
            let magnification = event.magnification
            let timestamp = event.timestamp
            guard Thread.isMainThread else { return event }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                self?.handleSystemMagnify(
                    phase: phase,
                    magnification: magnification,
                    timestamp: timestamp
                ) ?? false
            }
            return consumed ? nil : event
        }) {
            hasLocalMonitor = true
            let box = UncheckedSendableBox(localMonitor)
            teardownBag.registerMainActor {
                NSEvent.removeMonitor(box.value)
            }
        }
    }

    private func installEventTap() {
        let context = TapContext()
        context.router = self
        let retainedContext = Unmanaged.passRetained(context)

        guard let machPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.tapEventMask,
            callback: Self.eventTapCallback,
            userInfo: retainedContext.toOpaque()
        ) else {
            retainedContext.release()
            return
        }

        guard let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0) else {
            CFMachPortInvalidate(machPort)
            retainedContext.release()
            return
        }

        context.machPort = machPort
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)
        hasEventTap = true

        let portBox = UncheckedSendableBox(machPort)
        let sourceBox = UncheckedSendableBox(runLoopSource)
        let contextBox = UncheckedSendableBox(retainedContext)
        tapTeardownBag.registerMainActor {
            let ctx = contextBox.value.takeUnretainedValue()
            ctx.router = nil
            CGEvent.tapEnable(tap: portBox.value, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), sourceBox.value, .commonModes)
            CFMachPortInvalidate(portBox.value)
            ctx.machPort = nil
            contextBox.value.release()
        }
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, cgEvent, refcon in
        guard let refcon, Thread.isMainThread else {
            return Unmanaged.passUnretained(cgEvent)
        }
        let refconBox = UncheckedSendableBox(refcon)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            MainActor.assumeIsolated {
                let context = Unmanaged<TapContext>.fromOpaque(refconBox.value).takeUnretainedValue()
                if let port = context.machPort, context.router?.isActive == true {
                    CGEvent.tapEnable(tap: port, enable: true)
                }
            }
            return Unmanaged.passUnretained(cgEvent)
        }
        guard let nsEvent = NSEvent(cgEvent: cgEvent), nsEvent.type == .magnify else {
            return Unmanaged.passUnretained(cgEvent)
        }
        let phase = nsEvent.phase
        let magnification = nsEvent.magnification
        let timestamp = nsEvent.timestamp
        let shouldSwallow = MainActor.assumeIsolated { () -> Bool in
            let context = Unmanaged<TapContext>.fromOpaque(refconBox.value).takeUnretainedValue()
            guard let router = context.router, router.isActive else { return false }
            return router.handleSystemMagnify(
                phase: phase,
                magnification: magnification,
                timestamp: timestamp
            )
        }
        return shouldSwallow ? nil : Unmanaged.passUnretained(cgEvent)
    }
}
