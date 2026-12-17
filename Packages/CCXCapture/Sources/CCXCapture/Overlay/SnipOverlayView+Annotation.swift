import AppKit
import CCXAnnotate
import CCXCore

extension SnipOverlayView {
    // MARK: - Tool, Style & Stroke Size

    func setSelectedAnnotationID(_ id: UUID?) {
        guard annotations.selectedID != id else { return }
        undoCoalescer.resetScroll()
        let oldBox = annotations.selectedItem?.boundingBox
        annotations.selectedID = id
        let newBox = annotations.selectedItem?.boundingBox
        invalidateAnnotations(rect: Self.unionRect(oldBox, newBox))
    }

    func hitEditableAnnotation(at point: CGPoint) -> AnnotationItem? {
        AnnotationInteractionHelpers.hitEditableItem(in: annotations, activeTool: activeTool, at: point)
    }

    func setActiveTool(_ tool: AnnotationTool) {
        cancelActiveAnnotationDrag()
        commitInlineTextEditor()
        undoCoalescer.resetScroll()
        activeTool = tool
        if tool != .select {
            setSelectedAnnotationID(nil)
        }
        refresh()
    }

    func selectOrToggleTool(_ tool: AnnotationTool) {
        if activeTool == tool {
            setActiveTool(.select)
        } else {
            setActiveTool(tool)
        }
    }

    func applyStyle(_ style: AnnotationStyle) {
        undoCoalescer.resetScroll()
        currentStyle = style
        onStyleUpdated?(style)
        if let editor = inlineEditor {
            applyStyleToInlineEditor(editor, style: style)
            resizeInlineEditor(editor)
        } else {
            let oldBox = annotations.selectedItem?.boundingBox
            if annotations.updateSelectedStyle({ $0 = style }) {
                let newBox = annotations.selectedItem?.boundingBox
                invalidateAnnotations(rect: Self.unionRect(oldBox, newBox))
            }
        }
        refresh()
    }

    private func applyStyleToInlineEditor(_ editor: NSTextField, style: AnnotationStyle) {
        let font = NSFont.systemFont(ofSize: style.size.fontSize, weight: .bold)
        let color = style.color.nsColor
        let luminance = 0.299 * style.color.r + 0.587 * style.color.g + 0.114 * style.color.b
        let isDarkInk = luminance < 0.2
        editor.appearance = NSAppearance(named: isDarkInk ? .aqua : .darkAqua)
        editor.backgroundColor = isDarkInk
            ? NSColor.white.withAlphaComponent(0.76)
            : NSColor.black.withAlphaComponent(0.38)
        editor.textColor = color
        editor.font = font
        if let fieldEditor = editor.currentEditor() as? NSTextView {
            fieldEditor.textColor = color
            fieldEditor.font = font
            fieldEditor.insertionPointColor = color
            var typing = fieldEditor.typingAttributes
            typing[.foregroundColor] = color
            typing[.font] = font
            fieldEditor.typingAttributes = typing
        }
    }

    func handleSliderSizeEditingStateChanged(_ editing: Bool) {
        undoCoalescer.setSliderEditing(editing, selectedItemID: annotations.selectedID)
    }

    func handleToolbarSizeChanged(_ size: StrokeSize) {
        let targetID = annotations.selectedID
        let shouldRecordUndo = undoCoalescer.shouldRecordUndoForSliderChange(
            selectedItemID: targetID,
            isEditingText: isEditingText
        )
        let mutated = applyStrokeSize(size, recordUndo: shouldRecordUndo, showHUD: true)
        undoCoalescer.recordSliderChange(selectedItemID: targetID, didMutate: mutated)
    }

    @discardableResult
    func applyStrokeSize(_ size: StrokeSize, recordUndo: Bool, showHUD: Bool) -> Bool {
        currentStyle.size = size
        onStyleUpdated?(currentStyle)

        var mutatedSelected = false
        if let editor = inlineEditor {
            applyStyleToInlineEditor(editor, style: currentStyle)
            resizeInlineEditor(editor)
        } else {
            let oldSelectedBox = annotations.selectedItem?.boundingBox
            if annotations.updateSelectedStyle(recordUndo: recordUndo, { $0.size = size }) {
                mutatedSelected = true
                let newSelectedBox = annotations.selectedItem?.boundingBox
                invalidateAnnotations(rect: Self.unionRect(oldSelectedBox, newSelectedBox))
            }
        }

        if var draft = annotations.draft {
            let oldDraftBox = draft.boundingBox
            draft.style.size = size
            annotations.draft = draft
            invalidateAnnotations(rect: Self.unionRect(oldDraftBox, draft.boundingBox))
        }

        refresh()

        if showHUD {
            let selectedItem = annotations.selectedItem
            let effectiveTool = isEditingText ? .text : (selectedItem?.kind.tool ?? activeTool)
            let effectiveStyle = isEditingText ? currentStyle : (selectedItem?.style ?? currentStyle)
            sizeHUD.show(
                size: size,
                tool: effectiveTool,
                mosaicMode: effectiveStyle.mosaicMode,
                color: effectiveTool.usesColor ? effectiveStyle.color : nil,
                near: lastMousePoint,
                toolbarFrame: toolbar.isHidden ? nil : toolbar.frame,
                in: bounds,
                topInset: topInset
            )
        }
        return mutatedSelected
    }

    // MARK: - Mouse & Scroll Input

    override func mouseDown(with event: NSEvent) {
        pendingShiftColorCycle = false
        if cheatSheetView != nil {
            dismissCheatSheet()
            return
        }
        undoCoalescer.resetScroll()
        sizeHUD.hideImmediately()
        window?.makeKey()
        if !isEditingText {
            window?.makeFirstResponder(self)
        }
        let point = convert(event.locationInWindow, from: nil)
        guard point.x.isFinite, point.y.isFinite else { return }
        lastMousePoint = point

        if inlineEditor != nil {
            commitInlineTextEditor()
            activeDrag = .none
            refresh()
            return
        }

        if machine.isHovering {
            if machine.highlightedRect == nil ||
               !(machine.highlightedRect?.insetBy(dx: -1, dy: -1).contains(point) ?? false) {
                let tier1Local = hoverRectProvider?(toGlobal(point)).map {
                    $0.offsetBy(dx: -snapshot.screenFrame.minX, dy: -snapshot.screenFrame.minY)
                }
                lastTier1LocalRect = tier1Local
                machine.updateHover(detectedRect: tier1Local ?? bounds)
            }
            bumpAXEpoch(cancelPending: hasInFlightAXQuery)
            lastRefinedLocalRect = nil
            lastRefinedIsOverlayElement = false
            lastAXQueryPoint = nil
            onBeginInteraction?()
            selectionBeforeMachineDrag = selectedRect
            activeDrag = .selectionMachine
            machine.mouseDown(at: point)
            refresh()
            return
        }

        guard let selection = selectedRect else {
            selectionBeforeMachineDrag = selectedRect
            activeDrag = .selectionMachine
            machine.mouseDown(at: point)
            refresh()
            return
        }

        handleSelectedMouseDown(at: point, clickCount: event.clickCount, selection: selection)
    }

    private func handleSelectedMouseDown(at point: CGPoint, clickCount: Int, selection: CGRect) {
        // Selected annotation resize handles take precedence even while a drawing tool remains active.
        if let selected = annotations.selectedItem,
           let handle = selected.hitTestHandle(at: point, radius: 8) {
            activeDrag = .resizingAnnotation(initial: selected, handle: handle, didPushUndo: false)
            refresh()
            return
        }

        if SelectionStateMachine.hitTestHandle(at: point, rect: selection, radius: machine.handleHitRadius) != nil {
            setSelectedAnnotationID(nil)
            selectionBeforeMachineDrag = selectedRect
            activeDrag = .selectionMachine
            machine.mouseDown(at: point)
            refresh()
            return
        }

        if activeTool == .select {
            if selection.insetBy(dx: -4, dy: -4).contains(point),
               let hit = hitEditableAnnotation(at: point) {
                setSelectedAnnotationID(hit.id)
                currentStyle = hit.style
                if clickCount >= 2, case let .text(origin, content) = hit.kind {
                    activeDrag = .none
                    beginInlineTextEditor(at: origin, existing: hit, initialText: content, in: selection)
                    return
                }
                activeDrag = .movingAnnotation(initial: hit, startPoint: point, didPushUndo: false)
                refresh()
                return
            }

            setSelectedAnnotationID(nil)
            if clickCount >= 2, selection.contains(point) {
                finish(.copy(selection))
                return
            }
            selectionBeforeMachineDrag = selectedRect
            activeDrag = .selectionMachine
            machine.mouseDown(at: point)
            refresh()
            return
        }

        guard selection.contains(point) else {
            setSelectedAnnotationID(nil)
            activeDrag = .none
            refresh()
            return
        }

        if let hit = hitEditableAnnotation(at: point) {
            setSelectedAnnotationID(hit.id)
            if hit.kind.tool == activeTool {
                currentStyle = hit.style
            }
            if clickCount >= 2, case let .text(origin, content) = hit.kind {
                activeDrag = .none
                beginInlineTextEditor(at: origin, existing: hit, initialText: content, in: selection)
                return
            }
            activeDrag = .movingAnnotation(initial: hit, startPoint: point, didPushUndo: false)
            refresh()
            return
        }

        setSelectedAnnotationID(nil)
        switch activeTool {
        case .select:
            break
        case .counter:
            let badge = AnnotationItem(
                kind: .counter(center: point, number: annotations.nextCounterNumber),
                style: currentStyle
            )
            annotations.commit(badge)
            activeDrag = .none
            invalidateAnnotations(rect: badge.boundingBox)
        case .text:
            activeDrag = .none
            let fontSize = currentStyle.size.fontSize
            let minEditorHeight = ceil(fontSize * 1.45)
            let minEditorWidth = min(88, max(24, selection.width - 8))
            let minX = selection.minX + 4
            let maxX = max(minX, selection.maxX - minEditorWidth)
            let usableTop = min(selection.maxY - 4, max(bounds.minY + minEditorHeight, bounds.maxY - topInset - 4))
            let minY = min(usableTop, selection.minY + minEditorHeight)
            let startOrigin = CGPoint(
                x: min(max(point.x, minX), maxX),
                y: min(max(point.y + fontSize * 0.55, minY), usableTop)
            )
            beginInlineTextEditor(at: startOrigin, existing: nil, initialText: "", in: selection)
            return
        case .rectangle, .ellipse, .mosaic:
            let kind: AnnotationKind = switch activeTool {
            case .rectangle: .rectangle(CGRect(origin: point, size: .zero))
            case .ellipse: .ellipse(CGRect(origin: point, size: .zero))
            default: .mosaic(CGRect(origin: point, size: .zero), currentStyle.mosaicMode)
            }
            annotations.draft = AnnotationItem(kind: kind, style: currentStyle)
            activeDrag = .drawing(activeTool, origin: point)
        case .arrow:
            annotations.draft = AnnotationItem(kind: .arrow(start: point, end: point), style: currentStyle)
            activeDrag = .drawing(.arrow, origin: point)
        case .pen:
            annotations.draft = AnnotationItem(kind: .pen([point]), style: currentStyle)
            activeDrag = .drawing(.pen, origin: point)
            refresh()
            invalidateIncrementalAnnotations(
                rect: CGRect(origin: point, size: .zero),
                strokeWidth: currentStyle.size.lineWidth
            )
            return
        case .highlighter:
            annotations.draft = AnnotationItem(kind: .highlighter([point]), style: currentStyle)
            activeDrag = .drawing(.highlighter, origin: point)
            refresh()
            invalidateIncrementalAnnotations(
                rect: CGRect(origin: point, size: .zero),
                strokeWidth: currentStyle.size.highlighterWidth
            )
            return
        }
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        pendingShiftColorCycle = false
        let point = convert(event.locationInWindow, from: nil)
        guard point.x.isFinite, point.y.isFinite else { return }
        lastMousePoint = point
        let constrain = event.modifierFlags.contains(.shift)
        isShiftDown = constrain

        switch activeDrag {
        case .none:
            break
        case .selectionMachine:
            machine.mouseDragged(to: point, constrainSquare: constrain, moveOrigin: isSpaceDown)
        case let .drawing(tool, origin):
            let clamped = clampToSelection(point)
            switch updateDraft(tool: tool, origin: origin, current: clamped, constrain: constrain) {
            case .unchanged:
                return
            case let .incremental(paddedSegmentRect):
                invalidateIncrementalAnnotations(paddedOverlayRect: paddedSegmentRect)
                return
            case let .full(dirtyRect):
                invalidateAnnotations(rect: dirtyRect)
            }
        case let .movingAnnotation(initial, startPoint, didPushUndo):
            let rawDelta = CGSize(width: point.x - startPoint.x, height: point.y - startPoint.y)
            let delta = selectedRect.map {
                AnnotationInteractionHelpers.clampedTranslation(for: initial.boundingBox, desired: rawDelta, within: $0)
            } ?? rawDelta
            if !didPushUndo && hypot(delta.width, delta.height) >= 1 {
                annotations.beginMutationSnapshot()
                activeDrag = .movingAnnotation(initial: initial, startPoint: startPoint, didPushUndo: true)
            }
            if case let .movingAnnotation(_, _, pushed) = activeDrag, pushed {
                let oldBox = annotations.selectedItem?.boundingBox ?? initial.boundingBox
                let updated = initial.translated(by: delta)
                annotations.replaceItem(updated, recordUndo: false)
                invalidateAnnotations(rect: Self.unionRect(oldBox, updated.boundingBox))
            }
        case let .resizingAnnotation(initial, handle, didPushUndo):
            if !didPushUndo {
                annotations.beginMutationSnapshot()
                activeDrag = .resizingAnnotation(initial: initial, handle: handle, didPushUndo: true)
            }
            let oldBox = annotations.selectedItem?.boundingBox ?? initial.boundingBox
            let clamped = clampToSelection(point)
            let updated = initial.resized(handle: handle, to: clamped, constrain: constrain, within: selectedRect)
            annotations.replaceItem(updated, recordUndo: false)
            invalidateAnnotations(rect: Self.unionRect(oldBox, updated.boundingBox))
        }
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.x.isFinite, point.y.isFinite else {
            activeDrag = .none
            selectionBeforeMachineDrag = nil
            isSpaceDown = false
            refresh()
            return
        }
        lastMousePoint = point

        switch activeDrag {
        case .none:
            break
        case .selectionMachine:
            let priorSelection = selectionBeforeMachineDrag
            selectionBeforeMachineDrag = nil
            let wasFreshDrag: Bool
            if case .dragging = machine.state, machine.selectionRect != nil {
                wasFreshDrag = true
            } else {
                wasFreshDrag = false
            }
            machine.mouseUp(at: point)
            if selectionMode != .snip, let rect = selectedRect {
                activeDrag = .none
                isSpaceDown = false
                finish(selectionMode == .record ? .record(rect) : .ocr(rect))
                return
            }
            if let rect = selectedRect,
               wasFreshDrag || priorSelection == nil || !rectsNearlyEqual(rect, priorSelection) {
                toolbarAnchorPoint = point
            }
        case let .drawing(tool, _):
            let rect = annotations.draft?.boundingBox
            if let draft = annotations.draft, AnnotationInteractionHelpers.isMeaningfulDraft(draft, tool: tool) {
                annotations.commit(draft)
            } else {
                annotations.draft = nil
            }
            invalidateAnnotations(rect: rect)
        case .movingAnnotation, .resizingAnnotation:
            invalidateAnnotations(rect: annotations.selectedItem?.boundingBox)
        }

        activeDrag = .none
        isSpaceDown = false
        refresh()
    }

    override func rightMouseDown(with event: NSEvent) {
        pendingShiftColorCycle = false
        if cheatSheetView != nil {
            dismissCheatSheet()
            return
        }
        if isEditingText {
            cancelInlineTextEditor()
            refresh()
            return
        }
        if !machine.isHovering {
            if activeTool.isDrawingTool {
                setActiveTool(.select)
                return
            }
            window?.makeKey()
            window?.makeFirstResponder(self)
            let local = convert(event.locationInWindow, from: nil)
            resetSelection()
            primeWithMouseLocation(toGlobal(local))
            return
        }
        if hasSiblingSelection?() == true {
            onBeginInteraction?()
            window?.makeKey()
            window?.makeFirstResponder(self)
            let local = convert(event.locationInWindow, from: nil)
            primeWithMouseLocation(toGlobal(local))
            return
        }
        onFinish?(.cancel)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.window == nil || event.window === window {
            let local = convert(event.locationInWindow, from: nil)
            if containsPoint(local, allowClosedEdge: true) {
                lastMousePoint = local
            }
        }
        let handled = handleScrollThickness(
            deltaY: event.scrollingDeltaY,
            deltaX: event.scrollingDeltaX,
            isPrecise: event.hasPreciseScrollingDeltas,
            isDirectionInverted: event.isDirectionInvertedFromDevice,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            timestamp: event.timestamp
        )
        if !handled {
            super.scrollWheel(with: event)
        }
    }

    @discardableResult
    func handleScrollThickness(
        deltaY: CGFloat,
        deltaX: CGFloat = 0,
        isPrecise: Bool = true,
        isDirectionInverted: Bool = false,
        phase: NSEvent.Phase = [],
        momentumPhase: NSEvent.Phase = [],
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Bool {
        guard cheatSheetView == nil else { return false }
        guard selectedRect != nil else { return false }
        guard deltaY.isFinite, deltaX.isFinite, timestamp.isFinite else { return false }
        guard activeTool.showsStyleBar || annotations.selectedItem != nil || isEditingText else {
            return false
        }
        switch activeDrag {
        case .selectionMachine, .movingAnnotation, .resizingAnnotation:
            return false
        case .none, .drawing:
            break
        }
        guard momentumPhase.isEmpty else { return false }

        let isGestureEnd = phase.contains(.ended) || phase.contains(.cancelled)
        if phase.contains(.began) || isGestureEnd {
            undoCoalescer.resetScroll()
        }
        guard let progressDelta = AnnotationInteractionHelpers.scrollProgressDelta(
            deltaY: deltaY,
            deltaX: deltaX,
            isPrecise: isPrecise,
            isDirectionInverted: isDirectionInverted
        ) else {
            return isGestureEnd
        }

        let baseSize = isEditingText ? currentStyle.size : (annotations.selectedItem?.style.size ?? currentStyle.size)
        let nextSize = baseSize.adjusted(byProgressDelta: progressDelta)

        let targetID = annotations.selectedID
        let shouldRecordUndo = undoCoalescer.beginScrollStep(
            phase: phase,
            selectedItemID: targetID,
            isEditingText: isEditingText,
            willMutate: nextSize != baseSize,
            timestamp: timestamp
        )
        let mutated = applyStrokeSize(nextSize, recordUndo: shouldRecordUndo, showHUD: true)
        undoCoalescer.completeScrollStep(
            phase: phase,
            selectedItemID: targetID,
            didMutate: mutated,
            timestamp: timestamp
        )
        return true
    }

    // MARK: - Draft Helpers

    func clampToSelection(_ point: CGPoint) -> CGPoint {
        guard let rect = selectedRect else { return point }
        return CGPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    func updateDraft(tool: AnnotationTool, origin: CGPoint, current: CGPoint, constrain: Bool) -> DraftUpdateResult {
        guard let dirtyRect = AnnotationInteractionHelpers.updateDraftItem(
            annotations,
            tool: tool,
            origin: origin,
            current: current,
            constrain: constrain,
            within: selectedRect ?? bounds,
            mosaicMode: currentStyle.mosaicMode
        ) else {
            return .unchanged
        }
        if tool == .pen || tool == .highlighter {
            return .incremental(dirtyRect)
        }
        return .full(dirtyRect)
    }

    func cancelActiveAnnotationDrag() {
        switch activeDrag {
        case .drawing:
            let oldBox = annotations.draft?.boundingBox
            annotations.draft = nil
            activeDrag = .none
            invalidateAnnotations(rect: oldBox)
            refresh()
        case let .movingAnnotation(initial, _, didPushUndo),
             let .resizingAnnotation(initial, _, didPushUndo):
            let oldBox = annotations.selectedItem?.boundingBox
            if didPushUndo {
                _ = annotations.undo()
            } else {
                annotations.replaceItem(initial, recordUndo: false)
            }
            activeDrag = .none
            invalidateAnnotations(rect: Self.unionRect(oldBox, initial.boundingBox))
            refresh()
        case .none, .selectionMachine:
            break
        }
    }

    // MARK: - Inline Text Editor

    var isEditingText: Bool { inlineEditor != nil }

    private func beginInlineTextEditor(
        at origin: CGPoint,
        existing: AnnotationItem?,
        initialText: String,
        in selection: CGRect
    ) {
        cancelInlineTextEditor()
        let style = existing?.style ?? currentStyle
        currentStyle = style

        let field = LocalTextEditing.makeField(onCopy: onCopyText)
        field.appearance = NSAppearance(named: .darkAqua)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = NSColor.black.withAlphaComponent(0.38)
        field.focusRingType = .none
        field.usesSingleLineMode = false
        field.lineBreakMode = .byWordWrapping
        field.cell?.wraps = true
        field.font = NSFont.systemFont(ofSize: style.size.fontSize, weight: .bold)
        field.textColor = style.color.nsColor
        field.stringValue = initialText
        field.placeholderString = CCXL10n.text("Text", zh: "输入文字")
        field.delegate = self
        field.wantsLayer = true
        field.layer?.cornerRadius = 5
        field.layer?.cornerCurve = .continuous
        field.layer?.borderWidth = 1
        field.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.85).cgColor
        field.layer?.zPosition = 25

        editingTextOrigin = origin
        editingOriginalItem = existing
        editingOriginalStyle = style
        inlineEditor = field
        annotationView.editingTextItemID = existing?.id
        invalidateAnnotationCanvas()

        addSubview(field)
        resizeInlineEditor(field, clampedTo: selection)
        window?.makeFirstResponder(field)
        applyStyleToInlineEditor(field, style: style)
        refresh()
    }

    private func inlineTextMeasureWidth(for origin: CGPoint, in selectionRect: CGRect? = nil) -> CGFloat {
        let selection = selectionRect ?? self.selectedRect ?? bounds
        let maxAvailableWidth = max(24, selection.maxX - origin.x)
        return AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: "",
            fontSize: currentStyle.size.fontSize,
            maxAvailableWidth: maxAvailableWidth,
            maxAvailableHeight: max(18, selection.height)
        ).measureWidth
    }

    func resizeInlineEditor(_ field: NSTextField, clampedTo selectionRect: CGRect? = nil) {
        guard let origin = editingTextOrigin, origin.x.isFinite, origin.y.isFinite else { return }
        let selection = selectionRect ?? self.selectedRect ?? bounds
        let liveText = AnnotationInteractionHelpers.liveInlineEditorText(from: field)
        let usableBoundsMaxY = max(bounds.minY, bounds.maxY - topInset)
        let maxAvailableWidth = max(24, min(selection.maxX - origin.x, bounds.maxX - origin.x))
        let minHeight = ceil(currentStyle.size.fontSize * 1.45)
        let availableHeightInSelection = max(minHeight, origin.y - selection.minY)
        let maxHeight = max(minHeight, min(availableHeightInSelection, max(minHeight, usableBoundsMaxY - bounds.minY)))
        let layout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: liveText,
            fontSize: currentStyle.size.fontSize,
            maxAvailableWidth: maxAvailableWidth,
            maxAvailableHeight: maxHeight
        )
        let width = layout.frame.width
        let height = layout.frame.height
        let clampMinX = selection.width >= width ? selection.minX : bounds.minX
        let clampMaxX = selection.width >= width ? max(clampMinX, selection.maxX - width) : max(bounds.minX, bounds.maxX - width)
        let clampMinY = selection.height >= height ? selection.minY : bounds.minY
        let clampMaxY = selection.height >= height
            ? max(clampMinY, min(selection.maxY, usableBoundsMaxY) - height)
            : max(bounds.minY, usableBoundsMaxY - height)
        let frameX = min(max(layout.frame.origin.x, clampMinX), clampMaxX)
        let frameY = min(max(layout.frame.origin.y, clampMinY), clampMaxY)
        field.frame = CGRect(x: frameX, y: frameY, width: width, height: height)
    }

    func commitInlineTextEditor() {
        guard let field = inlineEditor else { return }
        let liveText = AnnotationInteractionHelpers.liveInlineEditorText(from: field)
        let trimmed = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = editingTextOrigin
        let existing = editingOriginalItem

        inlineEditor = nil
        editingTextOrigin = nil
        editingOriginalItem = nil
        editingOriginalStyle = nil
        annotationView.editingTextItemID = nil
        field.delegate = nil
        field.removeFromSuperview()

        if let existing {
            if trimmed.isEmpty {
                annotations.selectedID = existing.id
                annotations.deleteSelected()
            } else if let origin {
                let measureWidth = inlineTextMeasureWidth(for: origin)
                var updated = existing
                updated.kind = .text(origin: origin, content: liveText)
                updated.style = currentStyle
                updated.textMaxWidth = measureWidth
                annotations.replaceItem(updated, recordUndo: true)
                annotations.selectedID = updated.id
            }
        } else if !trimmed.isEmpty, let origin {
            let measureWidth = inlineTextMeasureWidth(for: origin)
            let item = AnnotationItem(
                kind: .text(origin: origin, content: liveText),
                style: currentStyle,
                textMaxWidth: measureWidth
            )
            annotations.commit(item)
        }

        window?.makeFirstResponder(self)
        invalidateAnnotationCanvas()
        refresh()
    }

    func cancelInlineTextEditor() {
        guard let field = inlineEditor else { return }
        let originalStyle = editingOriginalStyle
        let wasEditingExisting = editingOriginalItem != nil
        inlineEditor = nil
        editingTextOrigin = nil
        editingOriginalItem = nil
        editingOriginalStyle = nil
        annotationView.editingTextItemID = nil
        field.delegate = nil
        field.removeFromSuperview()
        if wasEditingExisting, let originalStyle {
            currentStyle = originalStyle
        }
        window?.makeFirstResponder(self)
        invalidateAnnotationCanvas()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = inlineEditor else { return }
        AnnotationInteractionHelpers.enforceInlineEditorTextLimit(on: field)
        resizeInlineEditor(field)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard inlineEditor != nil else { return }
        commitInlineTextEditor()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let mods = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
            if mods.contains(.shift) || mods.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                if let field = inlineEditor { resizeInlineEditor(field) }
                return true
            }
            commitInlineTextEditor()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelInlineTextEditor()
            refresh()
            return true
        }
        return false
    }
}
