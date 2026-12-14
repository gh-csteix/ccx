import AppKit
import os
import XCTest
@testable import CCXCore

@MainActor
final class LocalClipboardTests: XCTestCase {
    private final class Probe: NSObject, NSPasteboardItemDataProvider {
        let calls = OSAllocatedUnfairLock(initialState: 0)

        func pasteboard(
            _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
        ) {
            calls.withLock { $0 += 1 }
            item.setString(type == .fileURL ? "file:///tmp/fixture.png" : "#1020FF", forType: type)
        }
    }

    func testMenuNeverRequestsExternalTextOrFileContents() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(pasteboard: SystemClipboardPasteboard(board))
        for type in [NSPasteboard.PasteboardType.string, .fileURL, .png] {
            let probe = Probe()
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setDataProvider(probe, forTypes: [type]))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            let badge: ClipboardPinBadge = type == .fileURL ? .file : (type == .png ? .image : .text)
            XCTAssertTrue(store.hasPasteboardContent)
            XCTAssertEqual(store.peekPinBadge(), badge)
            XCTAssertNil(store.cachedClipboardIdentityIfKnown())
            XCTAssertEqual(store.peekPinBadge(), badge)
            XCTAssertEqual(probe.calls.withLock { $0 }, 0)
            if type == .string {
                guard case let .color(color) = store.readPinPayload() else { return XCTFail("Missing explicit pin") }
                XCTAssertEqual(color.hexString, "#1020FF")
                XCTAssertGreaterThan(probe.calls.withLock { $0 }, 0)
            }
        }
    }

    func testEditorCopyAndCutUseOnlyHostWriterAndFailedCutPreservesText() throws {
        _ = NSApplication.shared
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 50),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        var copied: [String] = []
        var succeeds = false
        let field = LocalTextEditing.makeField { text in
            copied.append(text)
            return succeeds
        }
        field.frame = try XCTUnwrap(panel.contentView).bounds
        field.stringValue = "copy💡now"
        panel.contentView?.addSubview(field)
        XCTAssertTrue(panel.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? LocalFieldEditor)
        XCTAssertTrue(editor.isFieldEditor)
        XCTAssertEqual(editor.writingToolsBehavior, .none)
        XCTAssertFalse(editor.isAutomaticTextCompletionEnabled)
        XCTAssertFalse(editor.isContinuousSpellCheckingEnabled)
        editor.setSelectedRange(NSRange(location: 4, length: 2))
        editor.copy(nil)
        editor.cut(nil)
        XCTAssertEqual(editor.string, "copy💡now")
        succeeds = true
        editor.cut(nil)
        XCTAssertEqual(editor.string, "copynow")
        XCTAssertEqual(copied, ["💡", "💡", "💡"])
        panel.makeFirstResponder(nil)
        XCTAssertEqual(field.stringValue, "copynow")
    }

    func testPrivateByDefaultAndOwnedCopiesRemainPinnable() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(pasteboard: SystemClipboardPasteboard(board))
        XCTAssertTrue(store.copyText("#120D50"))
        XCTAssertTrue(store.ownsCurrentPasteboardContent)
        for type in ClipboardStore.concealmentPasteboardTypes {
            XCTAssertNotNil(board.data(forType: type))
        }
        guard case .color = store.peekPinBadge() else { return XCTFail("Missing owned color") }
        let other = ClipboardStore(pasteboard: SystemClipboardPasteboard(board))
        XCTAssertEqual(other.peekPinBadge(), .empty)
        XCTAssertNil(other.readPinPayload())
        store.concealFromClipboardManagers = false
        XCTAssertTrue(store.copyText("opt out"))
        XCTAssertFalse(board.types?.contains(ClipboardStore.concealedPasteboardType) == true)
        XCTAssertEqual(other.peekPinBadge(), .text)
    }
}
