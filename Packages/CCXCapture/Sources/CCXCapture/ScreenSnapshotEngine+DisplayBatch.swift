import CoreGraphics
import Foundation

extension ScreenSnapshotEngine {
    typealias DisplayCaptureJob = @Sendable () async throws -> DisplaySnapshot

    /// Only interactive captures have a preferred display. Start the grace period after it
    /// succeeds, allowing all normal snapshots to finish even on a slow first capture.
    nonisolated static func collectSnapshots(
        _ jobs: [DisplayCaptureJob],
        preferredDisplayID: CGDirectDisplayID?,
        additionalDisplayTimeout: Duration = .milliseconds(1500)
    ) async throws -> [DisplaySnapshot] {
        try Task.checkCancellation()
        guard let first = jobs.first else { throw ScreenSnapshotError.noDisplays }
        if jobs.count == 1 { return [try await first()] }

        // A task group would wait for an unresponsive system call even after cancelAll().
        // Finishing this stream drops late images without keeping completed displays alive.
        let (results, writer) = AsyncStream<Result<DisplaySnapshot, Error>>.makeStream()
        let tasks = startCaptures(jobs, writer: writer)
        var deadline: Task<Void, Never>?
        defer {
            writer.finish()
            deadline?.cancel()
            for task in tasks { task.cancel() }
        }

        var snapshots: [DisplaySnapshot] = []
        var errors: [Error] = []
        for await result in results {
            switch result {
            case let .success(snapshot):
                snapshots.append(snapshot)
                if snapshot.displayID == preferredDisplayID,
                   snapshots.count + errors.count < jobs.count,
                   deadline == nil {
                    deadline = Task {
                        do { try await Task.sleep(for: additionalDisplayTimeout) } catch { return }
                        writer.finish()
                    }
                }
            case let .failure(error):
                errors.append(error)
            }
            if snapshots.count + errors.count == jobs.count { break }
        }
        try Task.checkCancellation()
        guard snapshots.isEmpty else { return snapshots }
        throw errors.first(where: isPermissionDeniedError) ?? errors.first ?? ScreenSnapshotError.captureFailed
    }

    private static func startCaptures(
        _ jobs: [DisplayCaptureJob],
        writer: AsyncStream<Result<DisplaySnapshot, Error>>.Continuation
    ) -> [Task<Void, Never>] {
        jobs.map { job in
            Task {
                do {
                    try Task.checkCancellation()
                    let snapshot = try await job()
                    writer.yield(.success(snapshot))
                } catch {
                    writer.yield(.failure(error))
                }
            }
        }
    }
}
