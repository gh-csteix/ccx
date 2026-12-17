import AppKit
import CCXCore
import Foundation
import QuartzCore

/// Floating Liquid Glass control HUD shown below/above/inside the recorded region across
/// `ready`, `recording`, `paused`, `finalizing`, and `completed` phases.
@MainActor
final class RecordingControlPanel: NSPanel, NSWindowDelegate {
    static let panelHeight: CGFloat = 44
    private static let cornerRadius: CGFloat = 14
    private static let pulseAnimationKey = "ccx.recording.pulse"

    var onSettingsChanged: ((RecordingSettings) -> Void)?
    var onStart: (() -> Void)?
    var onSkipCountdown: (() -> Void)?
    var onSwitchToSnip: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onQuickSave: (() -> Void)?
    var onReveal: (() -> Void)?
    var onDiscard: (() -> Void)?
    var onHUDFrameChanged: ((CGRect?) -> Void)?

    private(set) var renderedPhase: RecordingPhase = .ready
    private(set) var hasCustomPosition = false
    var isProgrammaticFrameUpdate = false
    private var lastRenderedSettings: RecordingSettings?
    private var lastRenderedTimerText = "00:00"
    private var lastRenderedFinalizingPercent: Int?
    private var settings: RecordingSettings
    private(set) var captureRect: CGRect
    var visibleFrame: CGRect
    private(set) var shadowInvalidationCountForTesting = 0
    private(set) var makeKeyAndOrderFrontCallCountForTesting = 0

    let contentContainer = ArrowCursorContainerView(frame: .zero)
    let readyRow = NSStackView()
    let countdownRow = NSStackView()
    let recordingRow = NSStackView()
    let finalizingRow = NSStackView()
    let completedRow = NSStackView()
    weak var activeRow: NSStackView?

    let formatControl = FormatSegmentedControl()
    let fpsPicker = FPSPickerControl()
    let systemAudioButton = HUDIconToggleButton(
        activeSymbol: "speaker.wave.2.fill",
        inactiveSymbol: "speaker.slash",
        activeTint: .systemCyan
    )
    let micButton = HUDIconToggleButton(
        activeSymbol: "mic.fill",
        inactiveSymbol: "mic.slash",
        activeTint: .systemGreen
    )
    let cursorButton = HUDIconToggleButton(
        activeSymbol: "cursorarrow",
        inactiveSymbol: "cursorarrow.slash",
        activeTint: .systemBlue
    )
    let countdownButton = HUDIconToggleButton(
        activeSymbol: "timer",
        inactiveSymbol: "timer",
        activeTint: .systemYellow
    )

    let countdownDot = NSView()
    let countdownLabel = NSTextField(labelWithString: "")

    let statusDot = NSView()
    let timerLabel = NSTextField(labelWithString: "00:00")
    let recordingBadgeLabel = NSTextField(labelWithString: "")
    let micLevelMeter = MicLevelMeterView()
    let pauseResumeButton = HUDIconToggleButton(
        activeSymbol: "pause.fill",
        inactiveSymbol: "pause.fill",
        activeTint: .white
    )

    let spinner = NSProgressIndicator()
    let finalizingLabel = NSTextField(labelWithString: CCXL10n.text("Finalizing...", zh: "正在生成…"))

    let summaryLabel = NSTextField(labelWithString: "")

    var visibleHUDFrameInScreen: CGRect? {
        guard alphaValue > 0, !ignoresMouseEvents else { return nil }
        return frame
    }
    var areAudioTogglesEnabled: Bool {
        systemAudioButton.isEnabled && micButton.isEnabled
    }
    var cursorButtonSymbolForTesting: String? { cursorButton.renderedSymbolNameForTesting }
    var contentContainerViewForTesting: ArrowCursorContainerView { contentContainer }
    var countdownToolTipForTesting: String? { countdownLabel.toolTip }

    var isReadyContainerVisible: Bool { activeRow === readyRow }
    var isCountdownContainerVisible: Bool { activeRow === countdownRow }
    var isRecordingContainerVisible: Bool { activeRow === recordingRow }
    var isFinalizingContainerVisible: Bool { activeRow === finalizingRow }
    var isCompletedContainerVisible: Bool { activeRow === completedRow }
    var countdownTextForTesting: String { countdownLabel.stringValue }
    var isMicLevelMeterVisible: Bool { !micLevelMeter.isHidden && activeRow === recordingRow }
    var micLevelForTesting: Float { micLevelMeter.level }
    var timerText: String { timerLabel.stringValue }
    var finalizingTextForTesting: String { finalizingLabel.stringValue }
    var summaryText: String { summaryLabel.stringValue }
    var summaryToolTipForTesting: String? { summaryLabel.toolTip }
    var isRecordingPulseActiveForTesting: Bool {
        statusDot.layer?.animation(forKey: Self.pulseAnimationKey) != nil
    }
    var isPopupMenuOpen: Bool { fpsPicker.isMenuOpen }
    var fpsBadgeText: String { fpsPicker.displayText }
    var recordingBadgeText: String { recordingBadgeLabel.stringValue }
    var availableFPSMenuOptions: [Int] { fpsPicker.currentOptions }
    var activeRowView: NSView? { activeRow }
    var contentContainerBounds: CGRect { contentContainer.bounds }
    var activeControlFramesInContent: [CGRect] {
        guard let activeRow else { return [] }
        return activeRow.arrangedSubviews
            .filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: contentContainer) }
    }

    override var canBecomeKey: Bool {
        switch renderedPhase {
        case .ready, .countdown, .completed:
            true
        case .recording, .paused, .finalizing:
            false
        }
    }
    override var canBecomeMain: Bool { false }

    init(captureRect: CGRect, visibleFrame: CGRect, settings: RecordingSettings) {
        self.captureRect = captureRect
        self.visibleFrame = visibleFrame
        self.settings = settings

        let initialSize = CGSize(width: 420, height: Self.panelHeight)
        let initialFrame = Self.frame(for: captureRect, size: initialSize, visibleFrame: visibleFrame)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Keep the control HUD strictly above the full-display interactive border panel.
        isFloatingPanel = true
        level = Self.panelLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        sharingType = .none
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        appearance = NSAppearance(named: .darkAqua)
        delegate = self

        buildHierarchy()
        contentContainer.onDoubleClick = { [weak self] in
            self?.resetCustomPosition()
        }
        contentContainer.autoresizingMask = [.width, .height]
        let surface = CCXLiquidGlassSurface.makeBackgroundView(
            cornerRadius: Self.cornerRadius,
            frame: CGRect(origin: .zero, size: initialSize),
            tintColor: NSColor(white: 0.09, alpha: 0.78),
            contentView: contentContainer
        )
        surface.appearance = NSAppearance(named: .darkAqua)
        surface.layer?.borderWidth = 0.75
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        contentView = surface
        initialFirstResponder = nil
        update(phase: .ready, settings: settings, elapsedSeconds: 0)
        makeFirstResponder(nil)
    }

    override func invalidateShadow() {
        shadowInvalidationCountForTesting += 1
        super.invalidateShadow()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        makeKeyAndOrderFrontCallCountForTesting += 1
        super.makeKeyAndOrderFront(sender)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           event.clickCount >= 2,
           let hitView = contentView?.hitTest(event.locationInWindow),
           hitView.mouseDownCanMoveWindow {
            contentContainer.mouseDown(with: event)
            return
        }
        super.sendEvent(event)
    }

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticFrameUpdate else { return }
        hasCustomPosition = true
        notifyHUDFrameChanged()
    }

    func resetCustomPosition() {
        guard hasCustomPosition else { return }
        hasCustomPosition = false
        resizeToFitActiveRow(recenter: true)
    }

    func updateCaptureRect(_ newRect: CGRect) {
        captureRect = newRect
        hasCustomPosition = false
        resizeToFitActiveRow(recenter: true)
    }

    func updateVisibleFrame(_ newVisibleFrame: CGRect) {
        guard !newVisibleFrame.isNull, !newVisibleFrame.isInfinite,
              newVisibleFrame.width > 0, newVisibleFrame.height > 0
        else { return }
        visibleFrame = newVisibleFrame
        var originMoved = false
        if hasCustomPosition {
            let clamped = Self.clampedFrame(frame, within: newVisibleFrame)
            if clamped.origin != frame.origin {
                isProgrammaticFrameUpdate = true
                setFrameOrigin(clamped.origin)
                isProgrammaticFrameUpdate = false
                originMoved = true
            }
        }
        let frameBeforeResize = frame
        resizeToFitActiveRow(recenter: !hasCustomPosition)
        if originMoved && frame == frameBeforeResize {
            notifyHUDFrameChanged()
        }
    }

    /// Stops animations, clears delegate and callbacks, and closes the panel cleanly.
    func tearDown() {
        stopRecordingPulse()
        spinner.stopAnimation(nil)
        micLevelMeter.setLevel(0)
        delegate = nil
        contentContainer.onDoubleClick = nil
        onSettingsChanged = nil
        onStart = nil; onSkipCountdown = nil; onSwitchToSnip = nil
        onTogglePause = nil; onStop = nil; onCancel = nil
        onCopy = nil; onSave = nil; onQuickSave = nil; onReveal = nil; onDiscard = nil
        onHUDFrameChanged = nil
        orderOut(nil)
        close()
    }

    func setTemporarilyHidden(_ hidden: Bool) {
        let nextAlpha: CGFloat = hidden ? 0 : 1
        let changed = alphaValue != nextAlpha || ignoresMouseEvents != hidden
        alphaValue = nextAlpha
        ignoresMouseEvents = hidden
        if changed {
            notifyHUDFrameChanged()
        }
    }

    func notifyHUDFrameChanged() {
        onHUDFrameChanged?(visibleHUDFrameInScreen)
    }

    /// Releases key window focus whenever the HUD is in a non-key capture phase so user
    /// typing and shortcuts (`Space`, `Return`, `Esc`, `⌘W`) go strictly to the recorded app.
    func resignKeyFocusIfNeeded() {
        guard !canBecomeKey else { return }
        makeFirstResponder(nil)
        guard isKeyWindow else { return }
        resignKey()
        if isVisible {
            orderOut(nil)
            orderFrontRegardless()
        }
    }

    func updateElapsedSeconds(_ elapsedSeconds: TimeInterval) {
        guard renderedPhase == .recording || renderedPhase == .paused else { return }
        let formatted = RecordingResult.formatDuration(elapsedSeconds)
        guard formatted != lastRenderedTimerText else { return }
        let lengthChanged = formatted.count != lastRenderedTimerText.count
        lastRenderedTimerText = formatted
        timerLabel.stringValue = formatted
        if lengthChanged {
            resizeToFitActiveRow(recenter: false)
        }
    }

    func updateMicrophoneLevel(_ level: Float) {
        guard renderedPhase == .recording, settings.effectiveMicrophone else {
            micLevelMeter.setLevel(0)
            return
        }
        micLevelMeter.setLevel(level)
    }

    func updateFinalizingProgress(_ progress: Double) {
        guard renderedPhase == .finalizing, settings.format == .gif else { return }
        let clamped = progress.isFinite ? min(max(progress, 0), 1) : 0
        let percent = Int((clamped * 100).rounded())
        guard percent != lastRenderedFinalizingPercent else { return }
        lastRenderedFinalizingPercent = percent
        let formatted = CCXL10n.text("Encoding GIF \(percent)%...", zh: "正在生成 GIF \(percent)%…")
        let lengthChanged = formatted.count != finalizingLabel.stringValue.count
        finalizingLabel.stringValue = formatted
        if lengthChanged {
            resizeToFitActiveRow(recenter: false)
        }
    }

    func update(phase: RecordingPhase, settings: RecordingSettings, elapsedSeconds: TimeInterval) {
        self.settings = settings
        let phaseChanged = renderedPhase != phase
        if !phaseChanged, lastRenderedSettings == settings {
            switch phase {
            case .recording, .paused:
                resignKeyFocusIfNeeded()
                updateElapsedSeconds(elapsedSeconds)
            case .finalizing:
                resignKeyFocusIfNeeded()
            case .ready, .countdown, .completed:
                break
            }
            return
        }

        renderedPhase = phase
        lastRenderedSettings = settings

        switch phase {
        case .ready:
            mountActiveRow(readyRow)
            lastRenderedTimerText = "00:00"
            formatControl.selectedFormat = settings.format
            fpsPicker.update(format: settings.format, selectedFPS: settings.effectiveFPS)

            let supportsAudio = settings.format.supportsAudio
            systemAudioButton.isEnabled = supportsAudio
            systemAudioButton.isActive = settings.effectiveSystemAudio
            systemAudioButton.toolTip = supportsAudio
                ? (
                    settings.effectiveSystemAudio
                        ? CCXL10n.text("System Audio: On", zh: "系统音频：开启")
                        : CCXL10n.text("System Audio: Off", zh: "系统音频：关闭")
                )
                : CCXL10n.text("System Audio (MP4 / MOV only)", zh: "系统音频（仅支持 MP4 / MOV）")

            micButton.isEnabled = supportsAudio
            micButton.isActive = settings.effectiveMicrophone
            micButton.toolTip = supportsAudio
                ? (
                    settings.effectiveMicrophone
                        ? CCXL10n.text("Microphone: On", zh: "麦克风：开启")
                        : CCXL10n.text("Microphone: Off", zh: "麦克风：关闭")
                )
                : CCXL10n.text("Microphone (MP4 / MOV only)", zh: "麦克风（仅支持 MP4 / MOV）")

            cursorButton.isActive = settings.showsCursor
            cursorButton.toolTip = settings.showsCursor
                ? CCXL10n.text("Mouse Cursor: Shown", zh: "鼠标指针：显示")
                : CCXL10n.text("Mouse Cursor: Hidden", zh: "鼠标指针：隐藏")

            countdownButton.isActive = settings.countdownSeconds > 0
            countdownButton.toolTip = settings.countdownSeconds > 0
                ? CCXL10n.text("Countdown: 3s", zh: "倒计时：3 秒")
                : CCXL10n.text("Countdown: Off", zh: "倒计时：关闭")
            micLevelMeter.setLevel(0)
            stopRecordingPulse()
            spinner.stopAnimation(nil)

        case .countdown(let remaining):
            mountActiveRow(countdownRow)
            stopRecordingPulse()
            spinner.stopAnimation(nil)
            micLevelMeter.setLevel(0)
            let secs = max(1, remaining)
            countdownLabel.stringValue = CCXL10n.text("Starting in \(secs)…", zh: "\(secs) 秒后开始…")

        case .recording:
            mountActiveRow(recordingRow)
            statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
            startRecordingPulse()
            let formatted = RecordingResult.formatDuration(elapsedSeconds)
            lastRenderedTimerText = formatted
            timerLabel.stringValue = formatted
            recordingBadgeLabel.stringValue = badgeSummary(for: settings, paused: false)
            recordingBadgeLabel.textColor = NSColor.white.withAlphaComponent(0.76)
            micLevelMeter.isHidden = !settings.effectiveMicrophone
            if !settings.effectiveMicrophone {
                micLevelMeter.setLevel(0)
            }
            pauseResumeButton.configure(
                symbol: "pause.fill",
                tint: .white,
                tooltip: CCXL10n.text("Pause", zh: "暂停"),
                isActive: false
            )
            spinner.stopAnimation(nil)

        case .paused:
            mountActiveRow(recordingRow)
            stopRecordingPulse()
            statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
            let formatted = RecordingResult.formatDuration(elapsedSeconds)
            lastRenderedTimerText = formatted
            timerLabel.stringValue = formatted
            recordingBadgeLabel.stringValue = badgeSummary(for: settings, paused: true)
            recordingBadgeLabel.textColor = NSColor.systemOrange
            micLevelMeter.isHidden = !settings.effectiveMicrophone
            micLevelMeter.setLevel(0)
            pauseResumeButton.configure(
                symbol: "play.fill",
                tint: .systemCyan,
                tooltip: CCXL10n.text("Resume", zh: "继续"),
                isActive: true
            )
            spinner.stopAnimation(nil)

        case .finalizing:
            mountActiveRow(finalizingRow)
            stopRecordingPulse()
            micLevelMeter.setLevel(0)
            lastRenderedFinalizingPercent = nil
            finalizingLabel.stringValue = settings.format == .gif
                ? CCXL10n.text("Encoding GIF...", zh: "正在生成 GIF…")
                : CCXL10n.text("Finalizing \(settings.format.label)...", zh: "正在生成 \(settings.format.label)…")
            spinner.startAnimation(nil)

        case .completed(let result):
            mountActiveRow(completedRow)
            stopRecordingPulse()
            micLevelMeter.setLevel(0)
            summaryLabel.stringValue = "\(result.format.label) · \(result.formattedDuration) · \(result.formattedFileSize)"
            let pxW = max(1, Int(result.pixelSize.width.rounded()))
            let pxH = max(1, Int(result.pixelSize.height.rounded()))
            summaryLabel.toolTip = "\(pxW) × \(pxH) · \(result.format.label) · \(result.formattedDuration) · \(result.formattedFileSize)"
            spinner.stopAnimation(nil)
        }

        resizeToFitActiveRow(recenter: phaseChanged)
        if !canBecomeKey {
            resignKeyFocusIfNeeded()
        }
    }

    private func startRecordingPulse() {
        guard let dotLayer = statusDot.layer else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            dotLayer.removeAnimation(forKey: Self.pulseAnimationKey)
            dotLayer.opacity = 1
            return
        }
        guard dotLayer.animation(forKey: Self.pulseAnimationKey) == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.32
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dotLayer.add(pulse, forKey: Self.pulseAnimationKey)
    }

    private func stopRecordingPulse() {
        statusDot.layer?.removeAnimation(forKey: Self.pulseAnimationKey)
        statusDot.layer?.opacity = 1
    }

    // MARK: - Test & Control Helpers

    func selectFormat(_ format: RecordingFormat) {
        var updated = settings
        updated.format = format
        settings = updated
        onSettingsChanged?(updated)
    }

    func selectFPS(_ fps: Int) {
        var updated = settings
        updated.setFPS(fps)
        guard updated != settings else { return }
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleSystemAudio() {
        guard settings.format.supportsAudio else { return }
        var updated = settings
        updated.capturesSystemAudio.toggle()
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleMicrophone() {
        guard settings.format.supportsAudio else { return }
        var updated = settings
        updated.capturesMicrophone.toggle()
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleCursor() {
        var updated = settings
        updated.showsCursor.toggle()
        settings = updated
        onSettingsChanged?(updated)
    }

    func toggleCountdown() {
        var updated = settings
        updated.countdownSeconds = (updated.countdownSeconds == 3) ? 0 : 3
        settings = updated
        onSettingsChanged?(updated)
    }
}
