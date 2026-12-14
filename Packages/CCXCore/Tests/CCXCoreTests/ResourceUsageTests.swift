import AppKit
@testable import CCXCore
import Foundation
import XCTest

final class ResourceUsageTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CCXResourceUsageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    func testCurrentPhysicalMemoryFootprintIsPositive() {
        let bytes = AppResourceMonitor.currentPhysicalMemoryBytes()
        XCTAssertNotNil(bytes)
        XCTAssertGreaterThan(bytes ?? 0, 0)
    }

    func testMemoryAndDiskByteFormatting() {
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(0), "0 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(512), "1 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(512 * 1024), "512 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(1024 * 1024 - 1), "1 MB")
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(42 * 1024 * 1024), "42 MB")
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(1024 * 1024 * 1024), "1.0 GB")
        XCTAssertEqual(ResourceUsageSnapshot.formatMemoryBytes(1_610_612_736), "1.5 GB")

        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(0), "0 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(420), "< 1 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(1_000), "1 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(245_000), "245 KB")
        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(2_400_000), "2.4 MB")
        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(24_000_000), "24 MB")
        XCTAssertEqual(ResourceUsageSnapshot.formatDiskBytes(1_250_000_000), "1.2 GB")

        let emptySnapshot = ResourceUsageSnapshot()
        XCTAssertEqual(emptySnapshot.formattedMemory, "—")
        XCTAssertEqual(emptySnapshot.formattedDiskCache, "0 KB")
    }

    func testRegularFilesByteSizeCountsOnlyRegularFilesAndIgnoresSymlinks() throws {
        let dir = try makeTempDirectory()
        let externalDir = try makeTempDirectory()

        let fileA = dir.appendingPathComponent("a.png")
        let fileB = dir.appendingPathComponent("b.json")
        try Data(repeating: 0x11, count: 1_500).write(to: fileA)
        try Data(repeating: 0x22, count: 500).write(to: fileB)

        // Subdirectories and symlinks inside cache directory must not be counted.
        let nestedDir = dir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 9_000).write(to: nestedDir.appendingPathComponent("ignored.png"))

        let outsideFile = externalDir.appendingPathComponent("secret.dat")
        try Data(repeating: 0x44, count: 50_000).write(to: outsideFile)
        let symlinkChild = dir.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at: symlinkChild, withDestinationURL: outsideFile)

        XCTAssertEqual(AppResourceMonitor.regularFilesByteSize(in: dir), 2_000)

        // A symlinked root directory must be ignored completely.
        let symlinkRoot = externalDir.appendingPathComponent("linked-cache")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: dir)
        XCTAssertEqual(AppResourceMonitor.regularFilesByteSize(in: symlinkRoot), 0)

        // Missing directory returns 0 safely.
        let missing = externalDir.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertEqual(AppResourceMonitor.regularFilesByteSize(in: missing), 0)

        // Multi-directory summation and (st_dev, st_ino) deduplication.
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSize(in: [dir, externalDir, missing]), 52_000)
        let dirWithDotSegment = dir.appendingPathComponent(".", isDirectory: true)
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSize(in: [dir, dir, dirWithDotSegment, externalDir]), 52_000)
    }

    func testTotalRegularFilesByteSizeRecursiveMeasuresNestedBundlesDeduplicatesAndIgnoresSymlinks() throws {
        let updatesRoot = try makeTempDirectory()
        let externalDir = try makeTempDirectory()

        // Simulate $TMPDIR/CCXUpdates/update-1/extracted/CCX.app/Contents/...
        let updateDir = updatesRoot.appendingPathComponent("update-1", isDirectory: true)
        let macOSDir = updateDir.appendingPathComponent("extracted/CCX.app/Contents/MacOS", isDirectory: true)
        let lprojDir = updateDir.appendingPathComponent("extracted/CCX.app/Contents/Resources/en.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lprojDir, withIntermediateDirectories: true)

        let topFile = updatesRoot.appendingPathComponent("top.bin")
        let zipFile = updateDir.appendingPathComponent("archive.zip")
        let binaryFile = macOSDir.appendingPathComponent("CCX")
        let stringsFile = lprojDir.appendingPathComponent("Localizable.strings")
        try Data(repeating: 0x01, count: 100).write(to: topFile)         // depth 0
        try Data(repeating: 0x02, count: 400).write(to: zipFile)         // depth 1
        try Data(repeating: 0x03, count: 5_000).write(to: binaryFile)    // depth 5
        try Data(repeating: 0x04, count: 250).write(to: stringsFile)     // depth 6

        // Hard-link to binaryFile inside the same tree must be deduplicated (counted once).
        let hardLinkCopy = updateDir.appendingPathComponent("CCX-hardlink")
        XCTAssertEqual(Darwin.link(binaryFile.path, hardLinkCopy.path), 0)

        // Symlink file & symlink directory pointing to huge external files must be ignored completely.
        let outsideHuge = externalDir.appendingPathComponent("huge.dat")
        try Data(repeating: 0xEE, count: 90_000).write(to: outsideHuge)
        try FileManager.default.createSymbolicLink(
            at: updateDir.appendingPathComponent("linked-file.dat"),
            withDestinationURL: outsideHuge
        )
        try FileManager.default.createSymbolicLink(
            at: updateDir.appendingPathComponent("linked-dir"),
            withDestinationURL: externalDir
        )

        // Default maxDepth (8) counts all nested regular files without double-counting hard links or following symlinks.
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot]), 5_750)

        // Passing overlapping ancestor + descendant directories deduplicates via (st_dev, st_ino).
        XCTAssertEqual(
            AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot, updateDir, macOSDir, updatesRoot]),
            5_750
        )

        // Depth bounds are enforced strictly.
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot], maxDepth: 0), 100)
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot], maxDepth: 1), 5_500) // top + zip + hardLinkCopy (depth 1!)
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot], maxDepth: 5), 5_500)
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot], maxDepth: 6), 5_750)
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [updatesRoot], maxDepth: -1), 0)

        // Symlink root directory returns 0 safely.
        let symlinkRoot = externalDir.appendingPathComponent("symlink-updates-root")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: updatesRoot)
        XCTAssertEqual(AppResourceMonitor.totalRegularFilesByteSizeRecursive(in: [symlinkRoot]), 0)
    }

    @MainActor
    func testResourceUsageCopyAndSymbolsFitSingleLineInSettingsInBothLanguages() {
        // Settings window is 368pt wide -> 336pt card -> 316pt inner width (10pt horizontal padding each side).
        let cardInnerWidth: CGFloat = 316.0
        let headerTitleFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let headerSubtitleFont = NSFont.systemFont(ofSize: 10.5)
        let memoryBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let itemTitleFont = NSFont.systemFont(ofSize: 11.0, weight: .semibold)
        let itemBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium)
        let itemDetailFont = NSFont.systemFont(ofSize: 10.5)

        // Header geometry: 24 icon + 9 spacing + [title/subtitle] + 9 spacing + [pill text + 14 padding] + 6 spacing + 12 chevron
        let headerFixedOverhead: CGFloat = 24 + 9 + 9 + 14 + 6 + 12
        // Expanded row geometry: 14 icon + 6 spacing = 20pt leading; HStack(spacing: 6) around Spacer(minLength: 6) = 18pt gap.
        let itemLine1Budget: CGFloat = cardInnerWidth - 20 - 18 // 278pt
        let itemDetailBudget: CGFloat = cardInnerWidth - 20 - 6 // 290pt (6pt safety margin)

        let worstSnapshots: [ResourceUsageSnapshot] = [
            ResourceUsageSnapshot(
                physicalMemoryBytes: 12_884_901_888, // 12.0 GB
                historyCount: 20,
                maxHistoryCount: 20,
                activePinCount: 64,
                diskCacheBytes: 999_000_000, // 999 MB
                retentionPolicy: nil
            ),
            ResourceUsageSnapshot(
                physicalMemoryBytes: 512 * 1024 * 1024, // 512 MB
                historyCount: 1,
                maxHistoryCount: 20,
                activePinCount: 1,
                diskCacheBytes: 500, // < 1 KB
                retentionPolicy: .keep20
            ),
            ResourceUsageSnapshot(
                physicalMemoryBytes: 256 * 1024 * 1024, // 256 MB
                historyCount: 12,
                maxHistoryCount: 20,
                activePinCount: 4,
                diskCacheBytes: 1_500_000_000, // 1.5 GB
                retentionPolicy: .clearAfter24Hours
            ),
            ResourceUsageSnapshot(
                physicalMemoryBytes: 128 * 1024 * 1024, // 128 MB
                historyCount: 8,
                maxHistoryCount: 20,
                activePinCount: 2,
                diskCacheBytes: 0,
                retentionPolicy: .clearOnQuit
            ),
            ResourceUsageSnapshot(
                physicalMemoryBytes: nil,
                historyCount: 0,
                maxHistoryCount: 20,
                activePinCount: 0,
                diskCacheBytes: 0,
                retentionPolicy: .disabled
            ),
        ]

        XCTAssertNotNil(NSImage(systemSymbolName: "cpu.fill", accessibilityDescription: nil))

        for language in CCXLanguage.allCases {
            CCXL10n.withLanguageForTesting(language) {
                let title = ResourceUsageSnapshot.headerTitle
                let subtitle = ResourceUsageSnapshot.headerSubtitle
                XCTAssertFalse(title.isEmpty)
                XCTAssertFalse(subtitle.isEmpty)
                XCTAssertFalse(title.contains("\n"))
                XCTAssertFalse(subtitle.contains("\n"))

                let titleWidth = ceil(NSAttributedString(string: title, attributes: [.font: headerTitleFont]).size().width)
                let subtitleWidth = ceil(NSAttributedString(string: subtitle, attributes: [.font: headerSubtitleFont]).size().width)

                for snapshot in worstSnapshots {
                    let pillWidth = ceil(
                        NSAttributedString(string: snapshot.formattedMemory, attributes: [.font: memoryBadgeFont]).size().width
                    )
                    let maxLeftWidth = cardInnerWidth - headerFixedOverhead - pillWidth
                    XCTAssertLessThanOrEqual(
                        titleWidth,
                        maxLeftWidth,
                        "[\(language.rawValue)] Header title '\(title)' measured \(titleWidth)pt, exceeding \(maxLeftWidth)pt budget"
                    )
                    XCTAssertLessThanOrEqual(
                        subtitleWidth,
                        maxLeftWidth,
                        "[\(language.rawValue)] Header subtitle '\(subtitle)' measured \(subtitleWidth)pt, exceeding \(maxLeftWidth)pt budget"
                    )

                    for autoUpdates in [true, false] {
                        let items = snapshot.guideItems(automaticallyChecksForUpdates: autoUpdates)
                        XCTAssertEqual(items.map(\.kind), ResourceUsageGuideItem.Kind.allCases)

                        for item in items {
                            XCTAssertNotNil(
                                NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil),
                                "Invalid SF Symbol: \(item.symbol)"
                            )
                            for text in [item.title, item.badge, item.detail] {
                                XCTAssertFalse(text.isEmpty)
                                XCTAssertFalse(text.contains("\n"))
                            }

                            let itemTitleW = ceil(
                                NSAttributedString(string: item.title, attributes: [.font: itemTitleFont]).size().width
                            )
                            let itemBadgeW = ceil(
                                NSAttributedString(string: item.badge, attributes: [.font: itemBadgeFont]).size().width
                            )
                            XCTAssertLessThanOrEqual(
                                itemTitleW + itemBadgeW,
                                itemLine1Budget,
                                "[\(language.rawValue)] Item '\(item.title)' + '\(item.badge)' measured \(itemTitleW + itemBadgeW)pt, exceeding \(itemLine1Budget)pt budget"
                            )

                            let detailW = ceil(
                                NSAttributedString(string: item.detail, attributes: [.font: itemDetailFont]).size().width
                            )
                            XCTAssertLessThanOrEqual(
                                detailW,
                                itemDetailBudget,
                                "[\(language.rawValue)] Item detail '\(item.detail)' measured \(detailW)pt, exceeding \(itemDetailBudget)pt budget"
                            )
                        }
                    }
                }
            }
        }
    }

    func testGuideDescribesHistoryStorageAndUpdateSchedulingWithoutClaimingMeasuredTraffic() throws {
        // SwiftPM uses the English fallback keys. Host tests exercise both bundled translations.
        let policies: [(SnipHistoryRetention?, String)] = [
            (nil, "On-disk history"),
            (.keep20, "On-disk history"),
            (.clearAfter24Hours, "24h disk history"),
            (.clearOnQuit, "RAM-only history"),
            (.disabled, "History off")
        ]
        try CCXL10n.withLanguageForTesting(.en) {
            for (policy, memoryLabel) in policies {
                let usesDisk = policy != .clearOnQuit && policy != .disabled
                let snapshot = ResourceUsageSnapshot(retentionPolicy: policy)
                for automatic in [false, true] {
                    let rows = snapshot.guideItems(automaticallyChecksForUpdates: automatic)
                    let items = Dictionary(uniqueKeysWithValues: rows.map { ($0.kind, $0) })
                    let memory = try XCTUnwrap(items[.memory]?.detail)
                    let storage = try XCTUnwrap(items[.storage]?.detail)
                    XCTAssertTrue(memory.hasPrefix(memoryLabel))
                    XCTAssertTrue(memory.contains("up to 5 closed pins"))
                    XCTAssertTrue(storage.hasPrefix(usesDisk ? "Private snip cache" : "No snip cache on disk"))
                    XCTAssertTrue(storage.hasSuffix(automatic ? "Daily update checks" : "No automatic update checks"))
                    XCTAssertFalse(storage.lowercased().contains("zero network"))
                    XCTAssertFalse(try XCTUnwrap(items[.idle]?.badge).contains("%"))
                    XCTAssertTrue(try XCTUnwrap(items[.capture]?.detail).contains("temporary files"))
                }
            }
        }
    }
}
