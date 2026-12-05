import Foundation

public struct UpdateDownloadProgress: Equatable, Sendable {
    public let bytesReceived: Int64
    public let totalBytes: Int64?

    public init(bytesReceived: Int64, totalBytes: Int64?) {
        self.bytesReceived = max(0, bytesReceived)
        if let totalBytes, totalBytes > 0 {
            self.totalBytes = totalBytes
        } else {
            self.totalBytes = nil
        }
    }

    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesReceived) / Double(totalBytes), 0.0), 1.0)
    }

    public var percentInt: Int? {
        guard let fraction else { return nil }
        return Int((fraction * 100.0).rounded())
    }
}

public enum UpdateFeedResponse: Equatable, Sendable {
    case updated(manifest: UpdateManifest, etag: String?)
    case notModified(etag: String?)
}

/// Pure-Foundation fail-closed HTTP client for VelaCloud update manifests and artifact streaming downloads.
/// Enforces HTTPS, host/CDN allowlists, redirect hop limits, bounded streaming manifest reads (<= 512 KiB),
/// ETag caching (`304 Not Modified`), exact byte-size checks, time-throttled progress emission,
/// and streaming disk downloads with zero in-memory buffering of large archives.
public final class UpdateFeedClient: @unchecked Sendable {
    public static let maxManifestBytes: Int = UpdateConstants.maxManifestBytes
    public static let maxRedirectHops: Int = UpdateConstants.maxRedirectHops
    public static let progressThrottleIntervalSeconds: TimeInterval = 0.1
    public static let defaultUserAgent: String = "VelaShot/0.2.3 (macOS)"

    public let manifestIdleTimeoutSeconds: TimeInterval
    public let manifestResourceTimeoutSeconds: TimeInterval
    public let downloadIdleTimeoutSeconds: TimeInterval
    public let downloadResourceTimeoutSeconds: TimeInterval
    public let progressThrottleInterval: TimeInterval

    private let baseConfiguration: URLSessionConfiguration
    private let nowProvider: @Sendable () -> TimeInterval

    public init(
        sessionConfiguration: URLSessionConfiguration? = nil,
        manifestIdleTimeoutSeconds: TimeInterval = 15,
        manifestResourceTimeoutSeconds: TimeInterval = 30,
        downloadIdleTimeoutSeconds: TimeInterval = 45,
        downloadResourceTimeoutSeconds: TimeInterval = 300,
        progressThrottleInterval: TimeInterval = UpdateFeedClient.progressThrottleIntervalSeconds,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        if let custom = sessionConfiguration?.copy() as? URLSessionConfiguration {
            self.baseConfiguration = custom
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.urlCache = nil
            cfg.httpCookieStorage = nil
            cfg.httpShouldSetCookies = false
            self.baseConfiguration = cfg
        }
        self.manifestIdleTimeoutSeconds = manifestIdleTimeoutSeconds
        self.manifestResourceTimeoutSeconds = manifestResourceTimeoutSeconds
        self.downloadIdleTimeoutSeconds = downloadIdleTimeoutSeconds
        self.downloadResourceTimeoutSeconds = downloadResourceTimeoutSeconds
        self.progressThrottleInterval = max(0, progressThrottleInterval)
        self.nowProvider = nowProvider
    }

    /// Fetches and decodes the update manifest using a bounded streaming `URLSessionDataDelegate`
    /// that caps RAM usage at `maxManifestBytes` (512 KiB) and enforces `maxRedirectHops` (5).
    public func fetchManifest(
        from feedURL: URL,
        etag: String? = nil,
        userAgent: String = UpdateFeedClient.defaultUserAgent
    ) async throws -> UpdateFeedResponse {
        guard UpdateSecurityValidator.isAllowedUpdateURL(feedURL) else {
            throw UpdateError.insecureURL(feedURL.absoluteString)
        }

        let trimmedETag = etag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveETag = (trimmedETag?.isEmpty == false) ? trimmedETag : nil

        var request = URLRequest(url: feedURL, timeoutInterval: manifestIdleTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let effectiveETag {
            request.setValue(effectiveETag, forHTTPHeaderField: "If-None-Match")
        }

        let config = makeSessionConfiguration(
            idleTimeout: manifestIdleTimeoutSeconds,
            resourceTimeout: manifestResourceTimeoutSeconds
        )
        let (statusCode, responseETag, payload) = try await streamBoundedManifest(
            request: request,
            feedURL: feedURL,
            configuration: config
        )

        if statusCode == 304 {
            return .notModified(etag: responseETag ?? effectiveETag)
        }

        guard (200...299).contains(statusCode) else {
            throw UpdateError.httpStatus(statusCode)
        }

        guard payload.count <= Self.maxManifestBytes else {
            throw UpdateError.manifestTooLarge(Int64(payload.count))
        }

        do {
            let manifest = try JSONDecoder().decode(UpdateManifest.self, from: payload)
            return .updated(manifest: manifest, etag: responseETag)
        } catch {
            throw UpdateError.malformedManifest(error.localizedDescription)
        }
    }

    /// Streams an update package directly to disk via `URLSessionDownloadTask` (zero RAM buffering),
    /// enforces HTTPS/host/redirect-hop checks on initial URL and every redirect hop, verifies exact
    /// byte length when `expectedSizeBytes > 0`, and verifies SHA-256 fail-closed.
    /// If any check fails, the partial/downloaded file is deleted immediately.
    public func downloadArtifact(
        from downloadURL: URL,
        feedURL: URL,
        expectedSHA256: String,
        expectedSizeBytes: Int64? = nil,
        destinationDirectory: URL,
        suggestedFilename: String,
        userAgent: String = UpdateFeedClient.defaultUserAgent,
        maxBytes: Int64 = UpdateConstants.maxDownloadBytes,
        sha256Hasher: @escaping @Sendable (URL) throws -> String,
        onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void
    ) async throws -> (fileURL: URL, verifiedSHA256: String) {
        guard UpdateSecurityValidator.isAllowedUpdateURL(downloadURL) else {
            throw UpdateError.insecureURL(downloadURL.absoluteString)
        }
        guard UpdateSecurityValidator.isAllowedDownloadURL(downloadURL, feedURL: feedURL) else {
            let host = UpdateSecurityValidator.normalizedHost(of: downloadURL) ?? downloadURL.absoluteString
            let expectedHost = UpdateSecurityValidator.normalizedHost(of: feedURL) ?? UpdateConstants.trustedDownloadHost
            throw UpdateError.untrustedDownloadHost(host: host, expectedHost: expectedHost)
        }
        guard let normalizedExpectedSHA = UpdateSecurityValidator.normalizedSHA256Hex(expectedSHA256) else {
            throw UpdateError.invalidChecksumFormat
        }

        let enforcedExpectedSize: Int64?
        if let expectedSizeBytes, expectedSizeBytes > 0 {
            if expectedSizeBytes > maxBytes {
                throw UpdateError.downloadTooLarge(expectedSizeBytes)
            }
            enforcedExpectedSize = expectedSizeBytes
        } else {
            enforcedExpectedSize = nil
        }

        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let safeFilename = (suggestedFilename as NSString).lastPathComponent
        let destinationURL = destinationDirectory.appendingPathComponent(
            safeFilename.isEmpty ? "VelaShotUpdate.dmg" : safeFilename,
            isDirectory: false
        )

        var request = URLRequest(url: downloadURL, timeoutInterval: downloadIdleTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let downloadedFileURL = try await streamDownload(
            request: request,
            feedURL: feedURL,
            destinationURL: destinationURL,
            maxBytes: maxBytes,
            expectedSizeBytes: enforcedExpectedSize,
            onProgress: onProgress
        )

        // Belt-and-suspenders exact byte-size check before hashing.
        if let enforcedExpectedSize {
            let actualSize = (try? FileManager.default.attributesOfItem(atPath: downloadedFileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
            if actualSize != enforcedExpectedSize {
                try? FileManager.default.removeItem(at: downloadedFileURL)
                throw UpdateError.downloadSizeMismatch(expected: enforcedExpectedSize, actual: actualSize)
            }
        }

        // Fail-closed SHA-256 verification on the written file.
        let actualRaw: String
        do {
            actualRaw = try await Task.detached(priority: .userInitiated) {
                try sha256Hasher(downloadedFileURL)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: downloadedFileURL)
            if let updateError = error as? UpdateError {
                throw updateError
            }
            throw UpdateError.networkFailure("SHA-256 verification failed: \(error.localizedDescription)")
        }

        guard let normalizedActual = UpdateSecurityValidator.normalizedSHA256Hex(actualRaw),
              UpdateSecurityValidator.verifySHA256Match(expected: normalizedExpectedSHA, actual: normalizedActual)
        else {
            try? FileManager.default.removeItem(at: downloadedFileURL)
            throw UpdateError.checksumMismatch(
                expected: normalizedExpectedSHA,
                actual: actualRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
        }

        return (downloadedFileURL, normalizedActual)
    }

    private func streamBoundedManifest(
        request: URLRequest,
        feedURL: URL,
        configuration: URLSessionConfiguration
    ) async throws -> (statusCode: Int, etag: String?, data: Data) {
        let taskBox = SessionTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = BoundedManifestFetchDelegate(
                    feedURL: feedURL,
                    maxBytes: Self.maxManifestBytes,
                    maxRedirectHops: Self.maxRedirectHops,
                    onComplete: { result in
                        continuation.resume(with: result)
                    }
                )
                let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                let task = session.dataTask(with: request)
                let alreadyCancelled = taskBox.attach(session: session, task: task)
                if alreadyCancelled {
                    task.cancel()
                    session.invalidateAndCancel()
                    delegate.failIfPending(.cancelled)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func streamDownload(
        request: URLRequest,
        feedURL: URL,
        destinationURL: URL,
        maxBytes: Int64,
        expectedSizeBytes: Int64?,
        onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void
    ) async throws -> URL {
        let taskBox = SessionTaskBox()
        let config = makeSessionConfiguration(
            idleTimeout: downloadIdleTimeoutSeconds,
            resourceTimeout: downloadResourceTimeoutSeconds
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamingDownloadDelegate(
                    feedURL: feedURL,
                    destinationURL: destinationURL,
                    maxBytes: maxBytes,
                    expectedSizeBytes: expectedSizeBytes,
                    maxRedirectHops: Self.maxRedirectHops,
                    progressThrottleInterval: progressThrottleInterval,
                    nowProvider: nowProvider,
                    onProgress: onProgress,
                    onComplete: { result in
                        continuation.resume(with: result)
                    }
                )
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: request)
                let alreadyCancelled = taskBox.attach(session: session, task: task)
                if alreadyCancelled {
                    task.cancel()
                    session.invalidateAndCancel()
                    delegate.failIfPending(.cancelled)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func makeSessionConfiguration(
        idleTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) -> URLSessionConfiguration {
        let cfg = (baseConfiguration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = idleTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        return cfg
    }

    static func validateRedirect(
        feedURL: URL,
        previousURL: URL? = nil,
        targetURL: URL?,
        hopCount: Int,
        maxHops: Int
    ) -> UpdateError? {
        if hopCount > maxHops {
            return .tooManyRedirects(maxHops)
        }
        guard let targetURL else {
            return .insecureURL("")
        }
        guard UpdateSecurityValidator.isAllowedUpdateURL(targetURL) else {
            return .insecureURL(targetURL.absoluteString)
        }
        // Prevent HTTPS -> HTTP downgrade on redirect (either relative to feedURL or the immediate previous hop).
        let targetScheme = targetURL.scheme?.lowercased()
        if feedURL.scheme?.lowercased() == "https", targetScheme != "https" {
            return .insecureURL(targetURL.absoluteString)
        }
        if previousURL?.scheme?.lowercased() == "https", targetScheme != "https" {
            return .insecureURL(targetURL.absoluteString)
        }
        // Enforce host stays within feed host or trusted download hosts/CDNs.
        guard UpdateSecurityValidator.isAllowedDownloadURL(targetURL, feedURL: feedURL) else {
            let host = UpdateSecurityValidator.normalizedHost(of: targetURL) ?? targetURL.absoluteString
            let expected = UpdateSecurityValidator.normalizedHost(of: feedURL) ?? UpdateConstants.trustedDownloadHost
            return .untrustedDownloadHost(host: host, expectedHost: expected)
        }
        return nil
    }

    static func mapNetworkError(_ error: Error) -> UpdateError {
        if let updateError = error as? UpdateError {
            return updateError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .networkTimeout
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
                return .networkOffline
            default:
                return .networkFailure(urlError.localizedDescription)
            }
        }
        return .networkFailure(error.localizedDescription)
    }
}

// MARK: - Task Cancellation Box

private final class SessionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionTask?
    private var isCancelled = false

    func attach(session: URLSession, task: URLSessionTask) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            return true
        }
        self.session = session
        self.task = task
        return false
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeTask = task
        let activeSession = session
        lock.unlock()
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
    }
}

// MARK: - Bounded Streaming Manifest Delegate

private final class BoundedManifestFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    typealias Output = (statusCode: Int, etag: String?, data: Data)

    private let feedURL: URL
    private let maxBytes: Int
    private let maxRedirectHops: Int
    private let lock = NSLock()

    private var onComplete: ((Result<Output, Error>) -> Void)?
    private var terminalError: UpdateError?
    private var redirectCount: Int = 0
    private var httpResponse: HTTPURLResponse?
    private var buffer = Data()

    init(
        feedURL: URL,
        maxBytes: Int,
        maxRedirectHops: Int,
        onComplete: @escaping (Result<Output, Error>) -> Void
    ) {
        self.feedURL = feedURL
        self.maxBytes = maxBytes
        self.maxRedirectHops = maxRedirectHops
        self.onComplete = onComplete
    }

    func failIfPending(_ error: UpdateError) {
        finish(with: .failure(error))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let hops = redirectCount
        lock.unlock()

        if let error = UpdateFeedClient.validateRedirect(
            feedURL: feedURL,
            previousURL: response.url,
            targetURL: request.url,
            hopCount: hops,
            maxHops: maxRedirectHops
        ) {
            recordTerminalError(error)
            task.cancel()
            completionHandler(nil)
            return
        }

        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            recordTerminalError(.networkFailure("Missing HTTP response"))
            completionHandler(.cancel)
            return
        }

        lock.lock()
        httpResponse = http
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()

        if http.statusCode == 304 {
            completionHandler(.allow)
            return
        }

        guard (200...299).contains(http.statusCode) else {
            recordTerminalError(.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }

        if response.expectedContentLength > Int64(maxBytes) {
            recordTerminalError(.manifestTooLarge(response.expectedContentLength))
            completionHandler(.cancel)
            return
        }

        if response.expectedContentLength > 0 {
            let reserve = min(maxBytes, Int(response.expectedContentLength))
            lock.lock()
            buffer.reserveCapacity(reserve)
            lock.unlock()
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var exceededBytes: Int64?

        lock.lock()
        if terminalError != nil {
            lock.unlock()
            dataTask.cancel()
            return
        }
        let nextCount = buffer.count + data.count
        if nextCount > maxBytes {
            exceededBytes = Int64(nextCount)
            buffer.removeAll(keepingCapacity: false)
            if terminalError == nil {
                terminalError = .manifestTooLarge(Int64(nextCount))
            }
        } else {
            buffer.append(data)
        }
        lock.unlock()

        if exceededBytes != nil {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()

        lock.lock()
        let recordedError = terminalError
        let response = httpResponse
        let data = buffer
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()

        if let recordedError {
            finish(with: .failure(recordedError))
            return
        }

        if let error {
            finish(with: .failure(UpdateFeedClient.mapNetworkError(error)))
            return
        }

        guard let response else {
            finish(with: .failure(UpdateError.networkFailure("Missing HTTP response")))
            return
        }

        finish(with: .success((response.statusCode, response.value(forHTTPHeaderField: "ETag"), data)))
    }

    private func recordTerminalError(_ error: UpdateError) {
        lock.lock()
        if terminalError == nil {
            terminalError = error
        }
        lock.unlock()
    }

    private func finish(with result: Result<Output, Error>) {
        lock.lock()
        let completion = onComplete
        onComplete = nil
        lock.unlock()
        completion?(result)
    }
}

// MARK: - Streaming Download Delegate

private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let feedURL: URL
    private let destinationURL: URL
    private let maxBytes: Int64
    private let expectedSizeBytes: Int64?
    private let maxRedirectHops: Int
    private let progressThrottleInterval: TimeInterval
    private let nowProvider: @Sendable () -> TimeInterval
    private let onProgress: @Sendable (UpdateDownloadProgress) -> Void
    private let lock = NSLock()

    private var onComplete: ((Result<URL, Error>) -> Void)?
    private var terminalError: UpdateError?
    private var movedDestinationURL: URL?
    private var redirectCount: Int = 0
    private var lastProgressEmitTime: TimeInterval = -.infinity
    private var emittedFinalCompleteBytes: Int64?

    init(
        feedURL: URL,
        destinationURL: URL,
        maxBytes: Int64,
        expectedSizeBytes: Int64?,
        maxRedirectHops: Int,
        progressThrottleInterval: TimeInterval,
        nowProvider: @escaping @Sendable () -> TimeInterval,
        onProgress: @escaping @Sendable (UpdateDownloadProgress) -> Void,
        onComplete: @escaping (Result<URL, Error>) -> Void
    ) {
        self.feedURL = feedURL
        self.destinationURL = destinationURL
        self.maxBytes = maxBytes
        self.expectedSizeBytes = expectedSizeBytes
        self.maxRedirectHops = maxRedirectHops
        self.progressThrottleInterval = progressThrottleInterval
        self.nowProvider = nowProvider
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func failIfPending(_ error: UpdateError) {
        finish(with: .failure(error))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let hops = redirectCount
        lock.unlock()

        if let error = UpdateFeedClient.validateRedirect(
            feedURL: feedURL,
            previousURL: response.url,
            targetURL: request.url,
            hopCount: hops,
            maxHops: maxRedirectHops
        ) {
            recordTerminalError(error)
            task.cancel()
            completionHandler(nil)
            return
        }

        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maxBytes || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maxBytes) {
            let observed = max(totalBytesWritten, totalBytesExpectedToWrite)
            recordTerminalError(.downloadTooLarge(observed))
            downloadTask.cancel()
            return
        }

        if let expectedSizeBytes, expectedSizeBytes > 0, totalBytesWritten > expectedSizeBytes {
            recordTerminalError(.downloadSizeMismatch(expected: expectedSizeBytes, actual: totalBytesWritten))
            downloadTask.cancel()
            return
        }

        let total: Int64?
        if totalBytesExpectedToWrite > 0 {
            total = totalBytesExpectedToWrite
        } else if let expectedSizeBytes, expectedSizeBytes > 0 {
            total = expectedSizeBytes
        } else {
            total = nil
        }

        let isComplete = (total != nil && totalBytesWritten >= total!)
        let now = nowProvider()

        // Time-only gating on the producer/delegate side (now - lastEmit >= 0.1s || isComplete)
        // to avoid spamming @MainActor hops on fast local/gigabit downloads.
        var shouldEmit = false
        lock.lock()
        if (now - lastProgressEmitTime) >= progressThrottleInterval || isComplete {
            lastProgressEmitTime = now
            if isComplete {
                emittedFinalCompleteBytes = totalBytesWritten
            }
            shouldEmit = true
        }
        lock.unlock()

        if shouldEmit {
            onProgress(UpdateDownloadProgress(bytesReceived: totalBytesWritten, totalBytes: total))
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode)
        {
            recordTerminalError(.httpStatus(http.statusCode))
            return
        }

        let fileManager = FileManager.default
        let actualSize = (try? fileManager.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? -1
        if actualSize > maxBytes {
            recordTerminalError(.downloadTooLarge(actualSize))
            return
        }

        if let expectedSizeBytes, expectedSizeBytes > 0, actualSize != expectedSizeBytes {
            recordTerminalError(.downloadSizeMismatch(expected: expectedSizeBytes, actual: actualSize))
            return
        }

        do {
            let parent = destinationURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: location, to: destinationURL)

            if actualSize >= 0 {
                var shouldEmitFinal = false
                lock.lock()
                if emittedFinalCompleteBytes != actualSize {
                    emittedFinalCompleteBytes = actualSize
                    lastProgressEmitTime = nowProvider()
                    shouldEmitFinal = true
                }
                movedDestinationURL = destinationURL
                lock.unlock()

                if shouldEmitFinal {
                    onProgress(UpdateDownloadProgress(bytesReceived: actualSize, totalBytes: actualSize))
                }
            } else {
                lock.lock()
                movedDestinationURL = destinationURL
                lock.unlock()
            }
        } catch {
            recordTerminalError(.networkFailure("Failed to store downloaded update: \(error.localizedDescription)"))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()

        lock.lock()
        let recordedError = terminalError
        let finalURL = movedDestinationURL
        lock.unlock()

        if let recordedError {
            try? FileManager.default.removeItem(at: destinationURL)
            finish(with: .failure(recordedError))
            return
        }

        if let error {
            try? FileManager.default.removeItem(at: destinationURL)
            finish(with: .failure(UpdateFeedClient.mapNetworkError(error)))
            return
        }

        if let finalURL {
            finish(with: .success(finalURL))
        } else {
            finish(with: .failure(UpdateError.networkFailure("Download completed without output file")))
        }
    }

    private func recordTerminalError(_ error: UpdateError) {
        lock.lock()
        if terminalError == nil {
            terminalError = error
        }
        lock.unlock()
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        let completion = onComplete
        onComplete = nil
        lock.unlock()
        completion?(result)
    }
}
