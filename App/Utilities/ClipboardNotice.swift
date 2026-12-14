import CCXCore
import Foundation

extension ClipboardStore.CopyResult {
    var message: String {
        let key: String
        switch self {
        case .failed: key = "Copy failed"
        case .changed: key = "New clipboard content kept"
        case .unavailable: key = "Original screenshot unavailable"
        case .copied: key = "Copied to Clipboard"
        }
        guard let url = Bundle.main.url(forResource: CCXL10n.currentLanguage.rawValue, withExtension: "lproj"),
              let bundle = Bundle(url: url) else { return key }
        return bundle.localizedString(forKey: key, value: key, table: "Clipboard")
    }
}

extension AppDelegate {
    func showCopyIssue(_ result: ClipboardStore.CopyResult) {
        toast.show(result.message, symbolName: result == .changed ? "doc.on.clipboard" : "exclamationmark.triangle")
        menuBarController?.refresh()
        settingsController?.updateHasClearableHistory(hasClearableCCXHistory)
    }
}
