import AppKit
import CCXAnnotate
import CCXCore

extension PinAnnotationController: NSTextFieldDelegate {
    // MARK: - Inline Text Editor Lifecycle

    var hasUnsavedInlineTextDraft: Bool {
        guard let field = inlineEditor else { return false }
        let liveText = AnnotationInteractionHelpers.liveInlineEditorText(from: field)
        let hasVisibleText = liveText.contains { !$0.isWhitespace && !$0.isNewline }
        if let existing = editingOriginalItem, case let .text(_, original) = existing.kind {
            return liveText != original || currentStyle != existing.style
        }
        return hasVisibleText
    }

    func commitInlineTextIfEditing(on panel: PinPanel) {
        guard isEditingText, let hostContentView else { return }
        commitInlineTextEditor(in: hostContentView, baseSize: panel.baseSize, on: panel)
        repositionToolbar(for: panel)
    }

    func cancelInlineTextIfEditing(on panel: PinPanel) {
        guard isEditingText else { return }
        cancelInlineTextEditor(in: hostContentView)
        onNeedRedraw?(nil)
        repositionToolbar(for: panel)
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let field = inlineEditor, let hostContentView, let hostPanel else { return }
        AnnotationInteractionHelpers.enforceInlineEditorTextLimit(on: field)
        syncInlineEditorAppearance(field, in: hostContentView, baseSize: hostPanel.baseSize)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard !isEndingInlineEdit, inlineEditor != nil, let hostContentView, let hostPanel else { return }
        commitInlineTextEditor(in: hostContentView, baseSize: hostPanel.baseSize, on: hostPanel)
        repositionToolbar(for: hostPanel)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let mods = NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
            if mods.contains(.shift) || mods.contains(.option) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                if let field = inlineEditor, let hostContentView, let hostPanel {
                    syncInlineEditorAppearance(field, in: hostContentView, baseSize: hostPanel.baseSize)
                }
                return true
            }
            if let hostContentView, let hostPanel {
                commitInlineTextEditor(in: hostContentView, baseSize: hostPanel.baseSize, on: hostPanel)
                repositionToolbar(for: hostPanel)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelInlineTextEditor(in: hostContentView)
            onNeedRedraw?(nil)
            if let hostPanel { repositionToolbar(for: hostPanel) }
            return true
        }
        return false
    }

    // MARK: - Inline Editor Presentation & Commit

    func beginInlineTextEditor(
        at origin: CGPoint,
        existing: AnnotationItem?,
        initialText: String,
        canvasBounds: CGRect,
        in contentView: NSView,
        panel: PinPanel
    ) {
        cancelInlineTextEditor(in: contentView)
        preEditStyle = currentStyle
        let style = existing?.style ?? currentStyle
        currentStyle = style
        onStyleUpdated?(style)

        let zoomY = (canvasBounds.height > 0 && contentView.bounds.height.isFinite)
            ? contentView.bounds.height / canvasBounds.height
            : 1
        let luminance = 0.299 * style.color.r + 0.587 * style.color.g + 0.114 * style.color.b
        let isDarkInk = luminance < 0.2
        let field = LocalTextEditing.makeField(onCopy: panel.onCopyText)
        field.appearance = NSAppearance(named: isDarkInk ? .aqua : .darkAqua)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = true
        field.backgroundColor = isDarkInk
            ? NSColor.white.withAlphaComponent(0.76)
            : NSColor.black.withAlphaComponent(0.38)
        field.focusRingType = .none
        field.usesSingleLineMode = false
        field.lineBreakMode = .byWordWrapping
        field.cell?.wraps = true
        field.font = NSFont.systemFont(ofSize: max(6, style.size.fontSize * zoomY), weight: .bold)
        field.textColor = style.color.nsColor
        field.stringValue = initialText
        field.placeholderString = CCXL10n.text("Text", zh: "输入文字")
        field.delegate = self
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        field.layer?.borderWidth = 1
        field.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.85).cgColor
        field.layer?.zPosition = 25

        editingTextOrigin = origin
        editingOriginalItem = existing
        lastSyncedInlineFontSize = nil
        lastSyncedInlineColor = nil
        inlineEditor = field
        contentView.addSubview(field)
        syncInlineEditorAppearance(field, in: contentView, baseSize: canvasBounds.size)

        panel.makeKey()
        panel.makeFirstResponder(field)
        syncInlineEditorAppearance(field, in: contentView, baseSize: canvasBounds.size)
        onNeedRedraw?(nil)
        repositionToolbar(for: panel)
    }

    func syncInlineEditorAppearance(_ field: NSTextField, in contentView: NSView, baseSize: CGSize) {
        guard let origin = editingTextOrigin,
              baseSize.width.isFinite, baseSize.height.isFinite,
              baseSize.width > 0, baseSize.height > 0,
              contentView.bounds.width.isFinite, contentView.bounds.height.isFinite,
              contentView.bounds.width > 0, contentView.bounds.height > 0
        else { return }
        let zoomX = contentView.bounds.width / baseSize.width
        let zoomY = contentView.bounds.height / baseSize.height
        let liveText = AnnotationInteractionHelpers.liveInlineEditorText(from: field)
        let layout = AnnotationInteractionHelpers.measureInlineTextLayout(
            origin: origin,
            text: liveText,
            fontSize: currentStyle.size.fontSize,
            maxAvailableWidth: baseSize.width - origin.x,
            maxAvailableHeight: origin.y
        )

        let viewWidth = layout.frame.width * zoomX
        let viewHeight = layout.frame.height * zoomY
        let viewX = min(max(layout.frame.minX * zoomX, 0), max(0, contentView.bounds.width - viewWidth))
        let viewY = min(max(layout.frame.minY * zoomY, 0), max(0, contentView.bounds.height - viewHeight))
        let targetFontSize = max(6, min(256, currentStyle.size.fontSize * zoomY))
        let styleChanged = lastSyncedInlineFontSize != targetFontSize || lastSyncedInlineColor != currentStyle.color
        let scaledFont = NSFont.systemFont(ofSize: targetFontSize, weight: .bold)
        let textColor = currentStyle.color.nsColor

        if styleChanged {
            let luminance = 0.299 * currentStyle.color.r + 0.587 * currentStyle.color.g + 0.114 * currentStyle.color.b
            let isDarkInk = luminance < 0.2
            let backdropColor = isDarkInk
                ? NSColor.white.withAlphaComponent(0.76)
                : NSColor.black.withAlphaComponent(0.38)
            field.appearance = NSAppearance(named: isDarkInk ? .aqua : .darkAqua)
            field.font = scaledFont
            field.textColor = textColor
            field.backgroundColor = backdropColor
        }
        field.frame = CGRect(x: viewX, y: viewY, width: viewWidth, height: viewHeight)

        if styleChanged, let editor = field.currentEditor() as? NSTextView {
            editor.font = scaledFont
            editor.textColor = textColor
            editor.insertionPointColor = textColor
            var typing = editor.typingAttributes
            typing[.font] = scaledFont
            typing[.foregroundColor] = textColor
            editor.typingAttributes = typing
            if let storage = editor.textStorage, storage.length > 0 {
                storage.addAttributes(
                    [.font: scaledFont, .foregroundColor: textColor],
                    range: NSRange(location: 0, length: storage.length)
                )
            }
            lastSyncedInlineFontSize = targetFontSize
            lastSyncedInlineColor = currentStyle.color
        }
    }

    func commitInlineTextEditor(in contentView: NSView, baseSize: CGSize, on panel: PinPanel?) {
        guard let field = inlineEditor else { return }
        isEndingInlineEdit = true
        defer { isEndingInlineEdit = false }

        let boundedValue = AnnotationInteractionHelpers.liveInlineEditorText(from: field)
        let hasVisibleText = boundedValue.contains { !$0.isWhitespace && !$0.isNewline }
        let origin = editingTextOrigin
        let existing = editingOriginalItem
        let resolvedBaseSize = (baseSize.width.isFinite && baseSize.width > 0)
            ? baseSize
            : (panel?.baseSize ?? hostPanel?.baseSize ?? .zero)
        let savedMaxWidth: CGFloat? = if let origin, resolvedBaseSize.width.isFinite, resolvedBaseSize.width > 0 {
            AnnotationInteractionHelpers.measureInlineTextLayout(
                origin: origin,
                text: boundedValue,
                fontSize: currentStyle.size.fontSize,
                maxAvailableWidth: resolvedBaseSize.width - origin.x,
                maxAvailableHeight: origin.y
            ).measureWidth
        } else {
            existing?.textMaxWidth
        }

        field.delegate = nil
        field.removeFromSuperview()
        inlineEditor = nil
        editingTextOrigin = nil
        editingOriginalItem = nil
        preEditStyle = nil
        lastSyncedInlineFontSize = nil
        lastSyncedInlineColor = nil

        if let existing {
            if !hasVisibleText {
                document.selectedID = existing.id
                document.deleteSelected()
            } else if let origin {
                var updated = existing
                updated.kind = .text(origin: origin, content: boundedValue)
                updated.style = currentStyle
                updated.textMaxWidth = savedMaxWidth
                if updated != existing {
                    document.replaceItem(updated, recordUndo: true)
                }
                document.selectedID = updated.id
            }
        } else if hasVisibleText, let origin {
            let item = AnnotationItem(
                kind: .text(origin: origin, content: boundedValue),
                style: currentStyle,
                textMaxWidth: savedMaxWidth
            )
            document.commit(item)
        }

        panel?.makeFirstResponder(contentView)
        onNeedRedraw?(nil)
    }

    func cancelInlineTextEditor(in contentView: NSView?) {
        guard let field = inlineEditor else { return }
        isEndingInlineEdit = true
        defer { isEndingInlineEdit = false }

        field.delegate = nil
        field.removeFromSuperview()
        inlineEditor = nil
        editingTextOrigin = nil
        editingOriginalItem = nil
        lastSyncedInlineFontSize = nil
        lastSyncedInlineColor = nil
        if let restored = preEditStyle {
            currentStyle = restored
            onStyleUpdated?(restored)
        }
        preEditStyle = nil
        if let contentView {
            hostPanel?.makeFirstResponder(contentView)
        }
    }
}
