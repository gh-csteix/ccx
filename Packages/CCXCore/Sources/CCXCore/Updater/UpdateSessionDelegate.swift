import Darwin
import Foundation
import os

/// Abstraction over HTTPS metadata fetches and streaming file downloads for testability.
public protocol AppUpdateTransport: Sendable {
    func fetchData(from url: URL, maxBytes: Int, userAgent: String) async throws -> Data
    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws
    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        expectedBytesHint: Int64?,
        userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws
}

public extension AppUpdateTransport {
    func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        expectedBytesHint: Int64?,
        userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await downloadFile(
            from: url,
            to: destinationURL,
            maxBytes: maxBytes,
            userAgent: userAgent,
            onProgress: onProgress
        )
    }
}

/// Ephemeral `URLSession`-backed transport enforcing HTTPS host allowlisting across redirects,
/// strict byte limits, rate-limit classification, and streaming progress delivery.
public final class URLSessionAppUpdateTransport: AppUpdateTransport {
    private let requestTimeout: TimeInterval
    private let resourceTimeout: TimeInterval

    public init(requestTimeout: TimeInterval = 20, resourceTimeout: TimeInterval = 300) {
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
    }

    public func fetchData(from url: URL, maxBytes: Int, userAgent: String) async throws -> Data {
        let allowGitHubAPIHost = url.host?.lowercased() == "api.github.com"
        guard Self.isAllowedRequestURL(url, destinationURL: nil, allowGitHubAPIHost: allowGitHubAPIHost) else {
            throw AppUpdateError.untrustedURL
        }
        guard maxBytes > 0 else {
            throw AppUpdateError.responseTooLarge
        }

        let request = makeRequest(url: url, userAgent: userAgent)
        return try await runStreamingRequest(
            request: request,
            destinationURL: nil,
            allowGitHubAPIHost: allowGitHubAPIHost,
            maxBytes: Int64(maxBytes),
            expectedBytesHint: nil,
            onProgress: nil
        )
    }

    public func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await downloadFile(
            from: url,
            to: destinationURL,
            maxBytes: maxBytes,
            expectedBytesHint: nil,
            userAgent: userAgent,
            onProgress: onProgress
        )
    }

    public func downloadFile(
        from url: URL,
        to destinationURL: URL,
        maxBytes: Int64,
        expectedBytesHint: Int64?,
        userAgent: String,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard Self.isAllowedRequestURL(url, destinationURL: destinationURL, allowGitHubAPIHost: false) else {
            throw AppUpdateError.untrustedURL
        }
        guard maxBytes > 0 else {
            throw AppUpdateError.responseTooLarge
        }

        let request = makeRequest(url: url, userAgent: userAgent)
        _ = try await runStreamingRequest(
            request: request,
            destinationURL: destinationURL,
            allowGitHubAPIHost: false,
            maxBytes: maxBytes,
            expectedBytesHint: expectedBytesHint,
            onProgress: onProgress
        )
    }

    /// Validates an initial, redirected, or final response URL according to request purpose:
    /// - File downloads (`destinationURL != nil`) and non-API metadata fetches (`SHA256SUMS.txt` /
    ///   `SHA256SUMS.txt.sig`, where `allowGitHubAPIHost == false`) must satisfy
    ///   `isAllowedRepoReleaseURL(..., requireGitHubHost: false)`, forbidding redirects to
    ///   `api.github.com` or other GitHub repositories.
    /// - GitHub Release API calls (`allowGitHubAPIHost == true`) allow `api.github.com` and
    ///   repository-scoped `github.com` release URLs.
    internal static func isAllowedRequestURL(
        _ url: URL,
        destinationURL: URL?,
        allowGitHubAPIHost: Bool
    ) -> Bool {
        if destinationURL != nil || !allowGitHubAPIHost {
            return AppUpdateURLPolicy.isAllowedRepoReleaseURL(url, requireGitHubHost: false)
        }
        if url.host?.lowercased() == "github.com" {
            return AppUpdateURLPolicy.isAllowedRepoReleaseURL(url, requireGitHubHost: true)
        }
        return AppUpdateURLPolicy.isAllowedGitHubAPIURL(url)
    }

    private func makeRequest(url: URL, userAgent: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.timeoutInterval = requestTimeout
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if url.host?.lowercased() == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        return request
    }

    private struct CancellationState {
        var cancelled = false
        var task: URLSessionDataTask?
    }

    private func runStreamingRequest(
        request: URLRequest,
        destinationURL: URL?,
        allowGitHubAPIHost: Bool,
        maxBytes: Int64,
        expectedBytesHint: Int64?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> Data {
        let cancelLock = OSAllocatedUnfairLock<CancellationState>(initialState: CancellationState())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamingUpdateSessionDelegate(
                    destinationURL: destinationURL,
                    allowGitHubAPIHost: allowGitHubAPIHost,
                    maxBytes: maxBytes,
                    expectedBytesHint: expectedBytesHint,
                    onProgress: onProgress,
                    continuation: continuation
                )
                let config = URLSessionConfiguration.ephemeral
                config.urlCredentialStorage = nil
                config.httpCookieStorage = nil
                config.httpShouldSetCookies = false
                config.httpCookieAcceptPolicy = .never
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.urlCache = nil
                config.timeoutIntervalForRequest = requestTimeout
                config.timeoutIntervalForResource = resourceTimeout

                let delegateQueue = OperationQueue()
                delegateQueue.name = "com.lizhichaox.ccx.updater-session"
                delegateQueue.maxConcurrentOperationCount = 1
                delegateQueue.qualityOfService = .utility

                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
                let task = session.dataTask(with: request)
                let alreadyCancelled: Bool = cancelLock.withLock { state in
                    if state.cancelled {
                        return true
                    }
                    state.task = task
                    return false
                }
                if alreadyCancelled {
                    session.invalidateAndCancel()
                    delegate.finishWithError(AppUpdateError.cancelled)
                    return
                }
                task.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            let task: URLSessionDataTask? = cancelLock.withLock { state in
                state.cancelled = true
                let current = state.task
                state.task = nil
                return current
            }
            task?.cancel()
        }
    }
}

internal final class StreamingUpdateSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxRedirects = 5

    private struct State {
        var buffer = Data()
        var receivedBytes: Int64 = 0
        var expectedBytes: Int64 = -1
        var lastReportedProgress: Double = -1
        var redirectCount: Int = 0
        var overrideError: AppUpdateError?
        var continuation: CheckedContinuation<Data, Error>?
    }

    private let destinationURL: URL?
    private let allowGitHubAPIHost: Bool
    private let maxBytes: Int64
    private let expectedBytesHint: Int64?
    private let onProgress: (@Sendable (Double) -> Void)?
    private let state: OSAllocatedUnfairLock<State>
    // Accessed exclusively on the URLSession's serial `delegateQueue` (never under `OSAllocatedUnfairLock`),
    // plus defensively closed in `deinit` if the session drops a completion callback.
    private var fileDescriptor: Int32 = -1

    init(
        destinationURL: URL?,
        allowGitHubAPIHost: Bool,
        maxBytes: Int64,
        expectedBytesHint: Int64?,
        onProgress: (@Sendable (Double) -> Void)?,
        continuation: CheckedContinuation<Data, Error>?
    ) {
        self.destinationURL = destinationURL
        self.allowGitHubAPIHost = allowGitHubAPIHost && destinationURL == nil
        self.maxBytes = maxBytes
        self.expectedBytesHint = expectedBytesHint
        self.onProgress = onProgress
        self.state = OSAllocatedUnfairLock(initialState: State(continuation: continuation))
        super.init()
    }

    deinit {
        _ = closeFileDescriptor()
    }

    /// Assigns an open descriptor solely for unit-testing `deinit` defensive FD closure.
    internal func adoptFileDescriptorForTesting(_ fd: Int32) {
        _ = closeFileDescriptor()
        fileDescriptor = fd
    }

    func finishWithError(_ error: AppUpdateError) {
        let continuation = state.withLock { state -> CheckedContinuation<Data, Error>? in
            let cont = state.continuation
            state.continuation = nil
            return cont
        }
        continuation?.resume(throwing: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let withinRedirectBudget: Bool = state.withLock { state in
            state.redirectCount += 1
            if state.redirectCount > Self.maxRedirects {
                state.overrideError = .untrustedURL
                return false
            }
            return true
        }
        guard withinRedirectBudget else {
            task.cancel()
            completionHandler(nil)
            return
        }

        let targetAllowed: Bool
        if let targetURL = request.url {
            targetAllowed = URLSessionAppUpdateTransport.isAllowedRequestURL(
                targetURL,
                destinationURL: destinationURL,
                allowGitHubAPIHost: allowGitHubAPIHost
            )
        } else {
            targetAllowed = false
        }

        guard targetAllowed else {
            state.withLock { $0.overrideError = .untrustedURL }
            task.cancel()
            completionHandler(nil)
            return
        }
        var sanitizedRequest = request
        sanitizedRequest.httpShouldHandleCookies = false
        sanitizedRequest.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitizedRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        sanitizedRequest.setValue(nil, forHTTPHeaderField: "Referer")
        completionHandler(sanitizedRequest)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            fail(task: dataTask, error: .invalidResponse, completionHandler: completionHandler)
            return
        }

        guard let finalURL = http.url,
              URLSessionAppUpdateTransport.isAllowedRequestURL(
                  finalURL,
                  destinationURL: destinationURL,
                  allowGitHubAPIHost: allowGitHubAPIHost
              )
        else {
            fail(task: dataTask, error: .untrustedURL, completionHandler: completionHandler)
            return
        }

        if http.statusCode == 429 {
            fail(task: dataTask, error: .rateLimited, completionHandler: completionHandler)
            return
        }
        if http.statusCode == 403 {
            let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            if remaining == "0" || retryAfter != nil {
                fail(task: dataTask, error: .rateLimited, completionHandler: completionHandler)
                return
            }
        }
        guard (200...299).contains(http.statusCode) else {
            fail(task: dataTask, error: .httpStatus(http.statusCode), completionHandler: completionHandler)
            return
        }

        let expectedLength = http.expectedContentLength
        if expectedLength > maxBytes {
            fail(task: dataTask, error: .responseTooLarge, completionHandler: completionHandler)
            return
        }
        if destinationURL != nil && expectedLength == 0 {
            fail(task: dataTask, error: .invalidResponse, completionHandler: completionHandler)
            return
        }

        let effectiveExpectedBytes: Int64
        if expectedLength > 0 {
            effectiveExpectedBytes = expectedLength
        } else if let hint = expectedBytesHint, hint > 0 {
            effectiveExpectedBytes = min(hint, maxBytes)
        } else {
            effectiveExpectedBytes = -1
        }

        if let destinationURL {
            let fd = Darwin.open(
                PrivateFileSecurity.normalizedPath(destinationURL.path),
                O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
            guard fd >= 0 else {
                fail(
                    task: dataTask,
                    error: .installFailed(AppUpdateInstaller.Messages.createTempDownloadFileFailed),
                    completionHandler: completionHandler
                )
                return
            }
            fileDescriptor = fd
        }

        state.withLock { $0.expectedBytes = effectiveExpectedBytes }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let preCheck: (proceed: Bool, nextTotal: Int64) = state.withLock { state in
            guard state.overrideError == nil else { return (false, 0) }
            let (nextTotal, overflow) = state.receivedBytes.addingReportingOverflow(Int64(data.count))
            if overflow || nextTotal > maxBytes {
                state.overrideError = .responseTooLarge
                return (false, 0)
            }
            return (true, nextTotal)
        }

        guard preCheck.proceed else {
            dataTask.cancel()
            return
        }

        if destinationURL != nil {
            guard fileDescriptor >= 0, PrivateFileSecurity.writeAllBytes(data, to: fileDescriptor).succeeded else {
                state.withLock { $0.overrideError = .installFailed(AppUpdateInstaller.Messages.writeDownloadedUpdateFailed) }
                dataTask.cancel()
                return
            }
        }

        let progressToEmit: Double? = state.withLock { state in
            guard state.overrideError == nil else { return nil }
            if destinationURL == nil {
                state.buffer.append(data)
            }
            state.receivedBytes = preCheck.nextTotal
            guard onProgress != nil, state.expectedBytes > 0 else { return nil }
            let ratio = min(max(Double(preCheck.nextTotal) / Double(state.expectedBytes), 0), 1)
            if state.lastReportedProgress < 0 || ratio - state.lastReportedProgress >= 0.01 || ratio >= 1.0 {
                state.lastReportedProgress = ratio
                return ratio
            }
            return nil
        }

        if let progressToEmit, let onProgress {
            onProgress(progressToEmit)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let hasFailure = error != nil || state.withLock { state in
            if state.overrideError == nil && error == nil && destinationURL != nil && state.receivedBytes <= 0 {
                state.overrideError = .invalidResponse
            }
            return state.overrideError != nil
        }
        let closeFailed: Bool
        if hasFailure {
            closeAndCleanupOnFailure()
            closeFailed = false
        } else if !closeFileDescriptor() {
            closeFailed = true
            if let destinationURL {
                _ = PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: destinationURL)
            }
        } else {
            closeFailed = false
        }

        let outcome: (CheckedContinuation<Data, Error>?, Result<Data, Error>, Bool) = state.withLock { state in
            guard let continuation = state.continuation else {
                return (nil, .failure(AppUpdateError.cancelled), false)
            }
            state.continuation = nil

            if let overrideError = state.overrideError {
                return (continuation, .failure(overrideError), false)
            }

            if let error {
                return (continuation, .failure(Self.mapError(error)), false)
            }

            if closeFailed {
                return (
                    continuation,
                    .failure(AppUpdateError.installFailed(AppUpdateInstaller.Messages.writeDownloadedUpdateFailed)),
                    false
                )
            }

            let emitFinalProgress = onProgress != nil && state.lastReportedProgress < 1.0
            if emitFinalProgress {
                state.lastReportedProgress = 1.0
            }
            return (continuation, .success(state.buffer), emitFinalProgress)
        }

        if outcome.2, let onProgress {
            onProgress(1.0)
        }
        if let continuation = outcome.0 {
            continuation.resume(with: outcome.1)
        }
    }

    private func fail(
        task: URLSessionDataTask,
        error: AppUpdateError,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        state.withLock { $0.overrideError = error }
        completionHandler(.cancel)
    }

    private func closeFileDescriptor() -> Bool {
        guard fileDescriptor >= 0 else { return true }
        let fd = fileDescriptor
        fileDescriptor = -1
        return Darwin.close(fd) == 0
    }

    private func closeAndCleanupOnFailure() {
        _ = closeFileDescriptor()
        if let destinationURL {
            _ = PrivateFileSecurity.removeOwnedRegularFileIfPresent(at: destinationURL)
        }
    }

    private static func mapError(_ error: Error) -> AppUpdateError {
        if let updateError = error as? AppUpdateError {
            return updateError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .timedOut,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .dataNotAllowed,
                 .internationalRoamingOff:
                return .networkUnavailable
            default:
                return .networkUnavailable
            }
        }
        return .networkUnavailable
    }
}
