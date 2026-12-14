import AppKit

/// Keep AppKit's field editor on the same local clipboard path as image and OCR copies.
@MainActor
public enum LocalTextEditing {
    public static func makeField(onCopy: ((String) -> Bool)?) -> NSTextField {
        let field = NSTextField(frame: .zero)
        let cell = LocalTextFieldCell(textCell: "")
        cell.onCopy = onCopy
        field.cell = cell
        field.isAutomaticTextCompletionEnabled = false
        if #available(macOS 15.2, *) {
            field.allowsWritingTools = false
        }
        field.isEditable = true
        field.isSelectable = true
        return field
    }

    public static func configure(_ textView: NSTextView) {
        textView.writingToolsBehavior = .none
        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isGrammarCheckingEnabled = false
    }
}

@MainActor
private final class LocalTextFieldCell: NSTextFieldCell {
    var onCopy: ((String) -> Bool)?
    private lazy var editor: LocalFieldEditor = {
        let view = LocalFieldEditor(frame: .zero)
        view.isFieldEditor = true
        view.isRichText = false
        view.allowsUndo = true
        view.onCopy = onCopy
        LocalTextEditing.configure(view)
        return view
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}

@MainActor
final class LocalFieldEditor: NSTextView {
    var onCopy: ((String) -> Bool)?

    override func becomeFirstResponder() -> Bool {
        // NSTextField reapplies its own editing preferences before handing off focus.
        LocalTextEditing.configure(self)
        return super.becomeFirstResponder()
    }

    private func copySelection() -> NSRange? {
        let range = selectedRange()
        let value = string as NSString
        guard range.length > 0, range.location <= value.length,
              range.length <= value.length - range.location,
              onCopy?(value.substring(with: range)) == true else { return nil }
        return range
    }

    override func copy(_ sender: Any?) {
        _ = copySelection()
    }

    override func cut(_ sender: Any?) {
        guard isEditable, let range = copySelection() else { return }
        insertText("", replacementRange: range)
    }
}
