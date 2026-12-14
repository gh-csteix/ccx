import AppKit

/// Scroll view hosting `PinSelectableTextView` that forwards trackpad pinch-to-zoom gestures
/// directly to the owning `PinPanel` instead of letting `NSScrollView` absorb them.
final class PinTextScrollView: NSScrollView {
    weak var hostPanel: PinPanel?

    override func magnify(with event: NSEvent) {
        hostPanel?.handleMagnify(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.control) {
            hostPanel?.handleScrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// Read-only selectable text view mounted over `.text` pins during text selection mode.
final class PinSelectableTextView: NSTextView {
    weak var hostPanel: PinPanel?

    override func copy(_ sender: Any?) {
        hostPanel?.copySelectedRange(from: self)
    }

    override func magnify(with event: NSEvent) {
        hostPanel?.handleMagnify(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        hostPanel?.dismissCheatSheet()
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        hostPanel?.dismissCheatSheet()
        super.rightMouseDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if let hostPanel {
            hostPanel.cancelOperation(sender)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        hostPanel?.makeContextMenu()
    }

    override func keyDown(with event: NSEvent) {
        if hostPanel?.cheatSheetPanel != nil {
            hostPanel?.keyDown(with: event)
            return
        }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        let char = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if event.keyCode == 53
            || PinPanel.isQuestionMarkKeyEvent(event)
            || (!flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option) && !flags.contains(.shift) && (char == "e" || char == "t")) {
            hostPanel?.keyDown(with: event)
            return
        }
        super.keyDown(with: event)
    }
}
