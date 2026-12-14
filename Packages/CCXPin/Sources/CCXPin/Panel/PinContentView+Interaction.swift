import AppKit
import CCXCore

extension PinContentView {
    // MARK: - Lazy Auxiliary Views

    func ensureHoverToolbarControl() -> PinHoverCircleButton {
        if let existing = hoverToolbarControl { return existing }
        let control = PinHoverCircleButton(style: .annotate, compact: false)
        control.isHidden = true
        control.target = self
        control.action = #selector(handleHoverToolbarButtonClick(_:))
        addSubview(control)
        hoverToolbarControl = control
        positionHoverToolbarButton()
        return control
    }

    func ensureHoverCloseControl() -> PinHoverCircleButton {
        if let existing = hoverCloseControl { return existing }
        let control = PinHoverCircleButton(style: .close, compact: usesCompactHoverCloseButton)
        control.isHidden = true
        control.target = self
        control.action = #selector(handleHoverCloseButtonClick(_:))
        addSubview(control)
        hoverCloseControl = control
        positionHoverCloseButton()
        return control
    }

    func ensureClickThroughBadge() -> PinClickThroughBadgeView {
        if let existing = clickThroughBadge { return existing }
        let badge = PinClickThroughBadgeView()
        badge.isHidden = true
        badge.layer?.zPosition = 42
        badge.setAccessibilityElement(false)
        addSubview(badge)
        clickThroughBadge = badge
        return badge
    }

    func ensureHUDView() -> PinHUDView {
        if let existing = hudView { return existing }
        let hud = PinHUDView()
        hud.isHidden = true
        hud.layer?.zPosition = 50
        hud.setAccessibilityElement(false)
        addSubview(hud)
        hudView = hud
        return hud
    }

    // MARK: - HUD & Click-Through Badge

    func showHUD(_ text: String) {
        hudGeneration &+= 1
        let expectedGeneration = hudGeneration
        hudHideTask?.cancel()
        hudHideTask = nil
        guard bounds.width >= 56 && bounds.height >= 28 else {
            hudView?.layer?.removeAllAnimations()
            hudView?.isHidden = true
            return
        }
        let hud = ensureHUDView()
        hud.layer?.removeAllAnimations()
        hud.setText(text)
        lastHUDText = text
        positionHUD()
        hud.alphaValue = 1
        hud.isHidden = false
        hudHideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled, let self, self.hudGeneration == expectedGeneration, let hud = self.hudView else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                hud.isHidden = true
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                hud.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.hudGeneration == expectedGeneration,
                          let hud = self.hudView,
                          hud.alphaValue <= 0.01
                    else { return }
                    hud.isHidden = true
                }
            }
        }
    }

    func hideHUD() {
        hudGeneration &+= 1
        hudHideTask?.cancel()
        hudHideTask = nil
        lastHUDText = nil
        hudView?.layer?.removeAllAnimations()
        hudView?.isHidden = true
    }

    func positionHUD() {
        guard let hudView else { return }
        let intrinsic = hudView.intrinsicContentSize
        let maxWidth = max(36, bounds.width - 12)
        let width = min(intrinsic.width, maxWidth)
        let height = intrinsic.height
        let targetFrame = CGRect(
            x: (bounds.midX - width / 2).rounded(),
            y: (bounds.midY - height / 2).rounded(),
            width: width,
            height: height
        )
        let frameChanged = hudView.frame != targetFrame
        if frameChanged {
            hudView.frame = targetFrame
        }
        if frameChanged || hudView.needsLayout {
            hudView.layoutSubtreeIfNeeded()
        }
    }

    func updateClickThroughBadge() {
        guard let panel,
              panel.state.isClickThrough,
              !panel.state.isThumbnail,
              bounds.width >= 64,
              bounds.height >= 36
        else {
            if clickThroughBadge?.isHidden == false {
                clickThroughBadge?.isHidden = true
            }
            return
        }
        let badge = ensureClickThroughBadge()
        let compact = bounds.width < 132 || bounds.height < 44
        badge.configure(compact: compact)
        let intrinsic = badge.intrinsicContentSize
        let inset: CGFloat = 8
        let maxWidth = max(22, bounds.width - inset * 2)
        let width = min(intrinsic.width, maxWidth)
        let height = intrinsic.height
        let targetFrame = CGRect(
            x: inset,
            y: max(inset, (bounds.maxY - inset - height).rounded()),
            width: width,
            height: height
        )
        let frameChanged = badge.frame != targetFrame
        if frameChanged {
            badge.frame = targetFrame
        }
        let wasHidden = badge.isHidden
        if wasHidden {
            badge.isHidden = false
        }
        if frameChanged || wasHidden || badge.needsLayout {
            badge.layoutSubtreeIfNeeded()
        }
    }

    // MARK: - Teardown & Interaction Reset

    func cancelPendingDragAndClicks() {
        pendingWindowDrag = nil
        lastPrimaryClick = nil
        updateHoverControlsVisibility()
    }

    func resetInteractionState() {
        pendingWindowDrag = nil
        lastPrimaryClick = nil
        lastDoubleClickActionTimestamp = 0
        isPointerInside = false
        hoverToolbarControl?.isHidden = true
        hoverCloseControl?.isHidden = true
        clickThroughBadge?.isHidden = true
        cachedCornerAnalysisImage = nil
        cachedCornerAnalysis = .square
        lastDirtyAnnotationCanvasRect = nil
    }

    func prepareForClose() {
        resetInteractionState()
        unmountTextSelectionView()
        imageLayer.contents = nil
        annotationOverlayView.isHidden = true
        annotationOverlayView.frame = .zero
        annotationOverlayView.layer?.contents = nil
        cachedAttributedText = nil
        cachedTextAccessibilityPreview = nil
    }

    // MARK: - Selectable Text Overlay

    func mountTextSelectionView(text: String) {
        unmountTextSelectionView()
        let scrollView = PinTextScrollView(frame: bounds)
        scrollView.hostPanel = panel
        scrollView.allowsMagnification = false
        scrollView.drawsBackground = false
        scrollView.backgroundColor = .clear
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = PinSelectableTextView(frame: CGRect(origin: .zero, size: bounds.size))
        LocalTextEditing.configure(textView)
        textView.hostPanel = panel
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.isRichText = false
        textView.allowsUndo = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.string = text
        textView.textColor = .textColor

        scrollView.documentView = textView
        // Keep text selection below lazy hover buttons, click-through badge, and HUD so corner
        // controls remain directly clickable while text selection is active.
        addSubview(scrollView, positioned: .above, relativeTo: annotationOverlayView)
        self.textSelectionScrollView = scrollView
        self.textSelectionTextView = textView
        layoutTextSelectionView()
    }

    func unmountTextSelectionView() {
        textSelectionTextView?.hostPanel = nil
        textSelectionTextView = nil
        textSelectionScrollView?.hostPanel = nil
        textSelectionScrollView?.removeFromSuperview()
        textSelectionScrollView = nil
    }

    private static let eagerTextSelectionLayoutUTF16Limit = 32_768

    func layoutTextSelectionView() {
        guard let panel,
              let scrollView = textSelectionScrollView,
              let textView = textSelectionTextView
        else { return }
        if scrollView.frame != bounds {
            scrollView.frame = bounds
        }
        let zoom = PinLayout.effectiveZoom(
            for: panel.baseSize,
            state: panel.state,
            usesDirectDrawing: usesDirectDrawing,
            backingScaleFactor: panel.effectiveBackingScaleFactor
        )
        let inset = PinLayout.textPadding * zoom
        let fontSize = max(6, 14 * zoom)
        if let currentFont = textView.font, abs(currentFont.pointSize - fontSize) > 0.05 {
            textView.font = .systemFont(ofSize: fontSize)
        } else if textView.font == nil {
            textView.font = .systemFont(ofSize: fontSize)
        }
        textView.textColor = .textColor
        let desiredInset = NSSize(width: inset, height: inset)
        if textView.textContainerInset != desiredInset {
            textView.textContainerInset = desiredInset
        }
        let contentWidth = max(1, bounds.width)
        textView.minSize = NSSize(width: contentWidth, height: max(1, bounds.height))
        textView.maxSize = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
        textView.textContainer?.containerSize = NSSize(
            width: max(1, contentWidth - inset * 2),
            height: .greatestFiniteMagnitude
        )
        textView.frame = CGRect(x: 0, y: 0, width: contentWidth, height: max(1, bounds.height))
        if (textView.string as NSString).length <= Self.eagerTextSelectionLayoutUTF16Limit {
            textView.sizeToFit()
        } else if let container = textView.textContainer {
            textView.layoutManager?.ensureLayout(forBoundingRect: scrollView.contentView.bounds, in: container)
        }
        if textView.frame.height < bounds.height {
            textView.frame = CGRect(x: 0, y: 0, width: contentWidth, height: bounds.height)
        }
    }

    // MARK: - Hover Controls & Tracking Areas

    private var canShowHoverToolbarButton: Bool {
        guard let panel,
              panel.canShowAnnotationToolbar,
              !panel.state.isThumbnail,
              !panel.state.isClickThrough,
              !panel.isToolbarVisible,
              pendingWindowDrag?.didStartMoving != true,
              bounds.width >= 84,
              bounds.height >= 52
        else { return false }
        return true
    }

    private var canShowHoverCloseButton: Bool {
        guard let panel,
              !panel.state.isClickThrough,
              !panel.isToolbarVisible,
              pendingWindowDrag?.didStartMoving != true,
              bounds.width >= 48,
              bounds.height >= 36
        else { return false }
        return true
    }

    private var usesCompactHoverCloseButton: Bool {
        guard let panel else { return false }
        return panel.state.isThumbnail || bounds.width < 84 || bounds.height < 52
    }

    func positionHoverToolbarButton() {
        guard let hoverToolbarControl else { return }
        let size = PinHoverCircleButton.standardDiameter
        let inset = PinHoverCircleButton.standardEdgeInset
        let targetFrame = CGRect(
            x: (bounds.maxX - inset - size).rounded(),
            y: inset,
            width: size,
            height: size
        )
        if hoverToolbarControl.frame != targetFrame {
            hoverToolbarControl.frame = targetFrame
        }
    }

    func positionHoverCloseButton() {
        guard let hoverCloseControl else { return }
        let compact = usesCompactHoverCloseButton
        hoverCloseControl.setCompact(compact)
        let size = PinHoverCircleButton.diameter(compact: compact)
        let inset = PinHoverCircleButton.edgeInset(compact: compact)
        let targetFrame = CGRect(
            x: inset,
            y: max(inset, (bounds.maxY - inset - size).rounded()),
            width: size,
            height: size
        )
        if hoverCloseControl.frame != targetFrame {
            hoverCloseControl.frame = targetFrame
            hoverCloseControl.layoutSubtreeIfNeeded()
        }
    }

    func updateHoverControlsVisibility() {
        updateHoverToolbarButtonVisibility()
        updateHoverCloseButtonVisibility()
    }

    private func updateHoverToolbarButtonVisibility() {
        let shouldShow = isPointerInside && canShowHoverToolbarButton
        guard shouldShow else {
            if hoverToolbarControl?.isHidden == false {
                hoverToolbarControl?.isHidden = true
            }
            return
        }
        let control = ensureHoverToolbarControl()
        let wasHidden = control.isHidden
        if wasHidden {
            control.updateLocalization()
            control.isHidden = false
        }
        positionHoverToolbarButton()
    }

    private func updateHoverCloseButtonVisibility() {
        let shouldShow = isPointerInside && canShowHoverCloseButton
        guard shouldShow else {
            if hoverCloseControl?.isHidden == false {
                hoverCloseControl?.isHidden = true
            }
            return
        }
        let control = ensureHoverCloseControl()
        let wasHidden = control.isHidden
        if wasHidden {
            control.updateLocalization()
            control.isHidden = false
        }
        positionHoverCloseButton()
    }

    @objc func handleHoverToolbarButtonClick(_ sender: Any?) {
        cancelPendingDragAndClicks()
        panel?.showAnnotationToolbar()
    }

    @objc func handleHoverCloseButtonClick(_ sender: Any?) {
        cancelPendingDragAndClicks()
        panel?.closePin(nil)
    }

    func clearTrackingAreas() {
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
            self.hoverTrackingArea = nil
        }
    }

    func refreshHoverTrackingAreas() {
        clearTrackingAreas()
        guard let panel, !panel.state.isClickThrough else {
            isPointerInside = false
            updateHoverControlsVisibility()
            return
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        if let controller = panel.activeAnnotationController, !controller.isCursorOverridePaused {
            options.insert(.mouseMoved)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        updateHoverControlsVisibility()
    }

    // MARK: - Mouse & Drag Handling

    private static var effectiveDoubleClickInterval: TimeInterval {
        let raw = NSEvent.doubleClickInterval
        return (raw.isFinite && raw >= 0.1 && raw <= 2.0) ? raw : 0.5
    }

    private func isDoubleClickEvent(_ event: NSEvent, atScreenPoint screenPoint: CGPoint) -> Bool {
        let doubleClickInterval = Self.effectiveDoubleClickInterval
        if event.clickCount >= 2 {
            // Prevent an accidental 3rd rapid click right after a double-click action from bouncing back.
            if event.clickCount == 3,
               event.timestamp > 0,
               lastDoubleClickActionTimestamp > 0 {
                let sinceAction = event.timestamp - lastDoubleClickActionTimestamp
                if sinceAction > 0 && sinceAction <= doubleClickInterval {
                    return false
                }
            }
            return true
        }
        guard event.timestamp > 0,
              let last = lastPrimaryClick,
              last.timestamp > 0
        else { return false }
        let delta = event.timestamp - last.timestamp
        guard delta > 0 && delta <= doubleClickInterval else { return false }
        let distance = hypot(screenPoint.x - last.screenPoint.x, screenPoint.y - last.screenPoint.y)
        return distance <= 6
    }

    private func consumeDoubleClick(timestamp: TimeInterval) {
        lastPrimaryClick = nil
        pendingWindowDrag = nil
        lastDoubleClickActionTimestamp = timestamp > 0 ? timestamp : 0
    }

    private func recordPrimaryClick(atScreenPoint screenPoint: CGPoint, timestamp: TimeInterval) {
        if timestamp > 0 {
            lastPrimaryClick = PrimaryClickRecord(timestamp: timestamp, screenPoint: screenPoint)
        } else {
            lastPrimaryClick = nil
        }
    }

    private func beginPendingWindowDrag(for panel: PinPanel) {
        pendingWindowDrag = PendingWindowDrag(
            startScreenPoint: mouseLocationProvider(),
            initialOrigin: panel.frame.origin,
            didStartMoving: false
        )
    }

    func handleMouseDown(with event: NSEvent) {
        guard let panel else { return }
        panel.dismissCheatSheet()
        pendingWindowDrag = nil
        panel.makeKey()

        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        let isDoubleClick = isDoubleClickEvent(event, atScreenPoint: screenPoint)

        if let controller = panel.activeAnnotationController {
            let effectiveClickCount = isDoubleClick ? max(event.clickCount, 2) : 1
            let point = convert(event.locationInWindow, from: nil)
            switch controller.handleMouseDown(at: point, clickCount: effectiveClickCount, in: self, panel: panel) {
            case .handled:
                if isDoubleClick {
                    consumeDoubleClick(timestamp: event.timestamp)
                } else {
                    lastPrimaryClick = nil
                }
                return
            case .doubleClickedEmptyToCommit:
                consumeDoubleClick(timestamp: event.timestamp)
                panel.closeToolbar(commit: true)
                return
            case .passThroughDragPin:
                if isDoubleClick {
                    consumeDoubleClick(timestamp: event.timestamp)
                    panel.closeToolbar(commit: true)
                    return
                }
                recordPrimaryClick(atScreenPoint: screenPoint, timestamp: event.timestamp)
                beginPendingWindowDrag(for: panel)
                return
            }
        }

        if isDoubleClick {
            consumeDoubleClick(timestamp: event.timestamp)
            if panel.state.isThumbnail {
                panel.toggleThumbnail()
            } else if panel.canShowAnnotationToolbar {
                panel.showAnnotationToolbar()
            } else {
                panel.toggleThumbnail()
            }
            return
        }

        recordPrimaryClick(atScreenPoint: screenPoint, timestamp: event.timestamp)
        beginPendingWindowDrag(for: panel)
    }

    func handleMouseDragged(with event: NSEvent) -> Bool {
        guard let panel else { return false }
        if var drag = pendingWindowDrag {
            let screenNow = mouseLocationProvider()
            let dx = screenNow.x - drag.startScreenPoint.x
            let dy = screenNow.y - drag.startScreenPoint.y
            guard dx.isFinite, dy.isFinite else { return true }
            if !drag.didStartMoving {
                guard hypot(dx, dy) >= 3.0 else { return true }
                drag.didStartMoving = true
                lastPrimaryClick = nil
                pendingWindowDrag = drag
                updateHoverControlsVisibility()
            }
            panel.setFrameOrigin(CGPoint(x: drag.initialOrigin.x + dx, y: drag.initialOrigin.y + dy))
            return true
        }
        guard let controller = panel.activeAnnotationController else { return false }
        let point = convert(event.locationInWindow, from: nil)
        controller.handleMouseDragged(at: point, constrain: event.modifierFlags.contains(.shift), in: self, panel: panel)
        return true
    }

    func handleMouseUp(with event: NSEvent) -> Bool {
        guard let panel else { return false }
        if let drag = pendingWindowDrag {
            pendingWindowDrag = nil
            if drag.didStartMoving {
                let screens = visibleScreensProvider()
                if !screens.isEmpty {
                    let clamped = PinLayout.clampedOriginToScreens(
                        panel.frame,
                        screens: screens,
                        keepFullyVisible: panel.state.isThumbnail
                    )
                    if clamped.origin != panel.frame.origin {
                        panel.setFrameOrigin(clamped.origin)
                    }
                }
                if isPointerInside {
                    let point = convert(event.locationInWindow, from: nil)
                    isPointerInside = bounds.contains(point)
                }
                updateHoverControlsVisibility()
            }
            return true
        }
        guard let controller = panel.activeAnnotationController else { return false }
        let point = convert(event.locationInWindow, from: nil)
        controller.handleMouseUp(at: point, in: self, panel: panel)
        return true
    }

    func handleMouseMoved(with event: NSEvent) -> Bool {
        guard let panel, let controller = panel.activeAnnotationController else { return false }
        let point = convert(event.locationInWindow, from: nil)
        controller.handleMouseMoved(at: point, in: self, baseSize: panel.baseSize)
        return true
    }

    func handleMouseEntered() {
        isPointerInside = true
        updateHoverControlsVisibility()
    }

    func handleMouseExited() {
        isPointerInside = false
        updateHoverControlsVisibility()
        panel?.activeAnnotationController?.handleMouseExited()
    }

    func handleRightMouseDown() -> Bool {
        panel?.dismissCheatSheet()
        cancelPendingDragAndClicks()
        if let panel, let controller = panel.activeAnnotationController, controller.handleRightMouseDown(on: panel) {
            return true
        }
        return false
    }
}
