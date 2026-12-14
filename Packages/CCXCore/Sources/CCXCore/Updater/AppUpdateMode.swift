import Foundation

public enum AppUpdateMode: String, CaseIterable, Sendable {
    case offline
    case manual
    case autoCheck
    case autoInstall

    public var automaticallyChecks: Bool { self == .autoCheck || self == .autoInstall }
}

extension AppUpdateManager {
    /// Host lifetime and user consent are independent. No sleeping task exists in
    /// offline/manual mode, and changing the preference takes effect immediately.
    internal func syncBackgroundSchedule() {
        guard schedulesBackgroundChecks, automaticallyChecksForUpdates, hasValidCurrentVersion else {
            scheduledCheckTask?.cancel()
            scheduledCheckTask = nil
            return
        }
        guard scheduledCheckTask == nil else { return }
        let interval = checkInterval.isFinite ? min(86_400, max(1, checkInterval)) : 86_400
        let remaining = lastCheckDate.map { interval + $0.timeIntervalSinceNow } ?? 0
        let initialDelay = max(15, min(interval, remaining))
        scheduledCheckTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(initialDelay), tolerance: .seconds(5))
                while !Task.isCancelled {
                    guard self?.schedulesBackgroundChecks == true else { return }
                    self?.checkForUpdatesInBackgroundIfDue()
                    try await Task.sleep(for: .seconds(interval), tolerance: .seconds(60))
                }
            } catch {
                return
            }
        }
    }
}
