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

extension LocalClipboardTests {
    func testLocalPolicyRejectsNetworkAndCloudPathsBeforeOpeningAnything() throws {
        for path in [
            "https://example.invalid/sample.png", "file://server.invalid/Share/a.png", "file:///net/nas/a.png",
            "file:///Network/Share/Photo.png", "file:///private/tmp/ccx-fixture/Library/Mobile%20Documents/a.png",
            "file:///private/tmp/ccx-fixture/LIBRARY/CloudStorage/Drive/a.png", "file:///tmp/../net/host/file"
        ] {
            let url = try XCTUnwrap(URL(string: path))
            XCTAssertNil(LocalFileAccess.candidatePath(url), path)
        }
        XCTAssertFalse(LocalFileAccess.isWritableDirectory(atPath: "/Volumes/CCX-Test-Unmounted-\(UUID())/Share"))
    }

    func testLocalPolicyAcceptsRegularFilesAndRejectsSymlinkAncestors() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("local")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("fixture.png")
        try Data("fixture".utf8).write(to: path)
        XCTAssertTrue(LocalFileAccess.isWritableDirectory(atPath: folder.path))
        let descriptor = try XCTUnwrap(LocalFileAccess.openImageFile(path))
        XCTAssertEqual(close(descriptor), 0)
        let link = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertFalse(LocalFileAccess.isWritableDirectory(atPath: link.path))
        XCTAssertNil(LocalFileAccess.openImageFile(link.appendingPathComponent("fixture.png")))
        XCTAssertNil(LocalFileAccess.openImageFile(folder))
    }
}
