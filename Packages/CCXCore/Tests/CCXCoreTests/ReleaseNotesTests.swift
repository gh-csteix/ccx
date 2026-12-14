@testable import CCXCore
import Foundation
import XCTest

final class ReleaseNotesTests: XCTestCase {
    override func tearDown() {
        CCXL10n.setLanguageOverrideForTesting(nil)
        super.tearDown()
    }

    func testDecodeAndBilingualLocalizationFollowsCCXL10n() throws {
        let json = """
        {
          "entries": [
            {
              "version": "0.12.1",
              "date": "2026-12-07",
              "summary": {
                "en": "Memory and focus polish",
                "zhHans": "内存与焦点优化"
              },
              "sections": [
                {
                  "kind": "improved",
                  "items": [
                    {
                      "title": {
                        "en": "Lower Idle Memory",
                        "zhHans": "更低的常驻内存"
                      },
                      "detail": {
                        "en": "Releases unused caches promptly.",
                        "zhHans": "及时释放闲置缓存。"
                      }
                    }
                  ]
                }
              ]
            }
          ]
        }
        """

        let catalog = try ReleaseNotesCatalog.decode(from: Data(json.utf8))
        XCTAssertEqual(catalog.entries.count, 1)
        XCTAssertEqual(ReleaseNotesCatalog.validate(catalog, expectedCurrentVersion: "0.12.1"), [])

        let entry = try XCTUnwrap(catalog.entries.first)
        XCTAssertEqual(entry.displayVersion, "v0.12.1")
        XCTAssertEqual(entry.semanticVersion, AppSemanticVersion(major: 0, minor: 12, patch: 1))

        CCXL10n.withLanguageForTesting(.en) {
            XCTAssertEqual(entry.summary.localized, "Memory and focus polish")
            XCTAssertEqual(ReleaseNoteSectionKind.added.localizedTitle, "New")
            XCTAssertEqual(ReleaseNoteSectionKind.improved.localizedTitle, "Improved")
            XCTAssertEqual(ReleaseNoteSectionKind.fixed.localizedTitle, "Fixed")
            XCTAssertEqual(ReleaseNoteSectionKind.security.localizedTitle, "Security")
        }

        CCXL10n.withLanguageForTesting(.zhHans) {
            XCTAssertEqual(entry.summary.localized, "内存与焦点优化")
            XCTAssertEqual(ReleaseNoteSectionKind.added.localizedTitle, "新增")
            XCTAssertEqual(ReleaseNoteSectionKind.improved.localizedTitle, "优化")
            XCTAssertEqual(ReleaseNoteSectionKind.fixed.localizedTitle, "修复")
            XCTAssertEqual(ReleaseNoteSectionKind.security.localizedTitle, "安全")
        }
    }

    func testValidationDetectsOrderingDatesCurrentVersionAndCopyDefects() {
        XCTAssertFalse(ReleaseNotesCatalog.validate(.empty).isEmpty)

        let item = ReleaseNoteItem(
            title: LocalizedReleaseText(en: "Title", zhHans: "标题"),
            detail: LocalizedReleaseText(en: "Detail", zhHans: "说明")
        )
        let validSection = ReleaseNoteSection(kind: .added, items: [item])

        let validCatalog = ReleaseNotesCatalog(entries: [
            ReleaseNoteEntry(
                version: "0.12.1",
                date: "2026-12-07",
                summary: LocalizedReleaseText(en: "Current", zhHans: "当前"),
                sections: [validSection]
            ),
            ReleaseNoteEntry(
                version: "0.12.0",
                date: "2026-12-06",
                summary: LocalizedReleaseText(en: "Previous", zhHans: "上一版"),
                sections: [validSection]
            ),
        ])
        XCTAssertEqual(ReleaseNotesCatalog.validate(validCatalog, expectedCurrentVersion: "0.12.1"), [])
        XCTAssertFalse(ReleaseNotesCatalog.validate(validCatalog, expectedCurrentVersion: "0.13.0").isEmpty)

        let defectiveCatalog = ReleaseNotesCatalog(entries: [
            ReleaseNoteEntry(
                version: "0.12",
                date: "2026-02-30",
                summary: LocalizedReleaseText(en: " Untrimmed", zhHans: ""),
                sections: [validSection, validSection]
            ),
            ReleaseNoteEntry(
                version: "0.12.1",
                date: "2026-12-07",
                summary: LocalizedReleaseText(en: "Line1\nLine2", zhHans: "正常"),
                sections: [ReleaseNoteSection(kind: .fixed, items: [])]
            ),
        ])
        let issues = ReleaseNotesCatalog.validate(defectiveCatalog)
        XCTAssertTrue(issues.contains { $0.contains("canonical X.Y.Z") })
        XCTAssertTrue(issues.contains { $0.contains("invalid YYYY-MM-DD") })
        XCTAssertTrue(issues.contains { $0.contains("leading or trailing whitespace") })
        XCTAssertTrue(issues.contains { $0.contains("must not be empty") })
        XCTAssertTrue(issues.contains { $0.contains("duplicate section kind") })
        XCTAssertTrue(issues.contains { $0.contains("strictly descending") })
        XCTAssertTrue(issues.contains { $0.contains("must not contain newlines") })
        XCTAssertTrue(issues.contains { $0.contains("must contain at least one item") })
    }

    func testLoadReturnsEmptyCatalogWhenResourceMissing() {
        XCTAssertEqual(
            ReleaseNotesCatalog.load(from: Bundle(for: Self.self), resourceName: "NonExistentReleaseNotes"),
            .empty
        )
    }

    func testReleasesIndexURLPointsToOfficialGitHubReleases() {
        XCTAssertEqual(
            AppUpdateURLPolicy.releasesIndexURL.absoluteString,
            "https://github.com/gh-csteix/ccx/releases"
        )
    }
}
