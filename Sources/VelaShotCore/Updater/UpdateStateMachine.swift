import Foundation

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case comingSoon(UpdateComingSoonInfo)
    case updateAvailable(UpdateReleaseInfo)
    case incompatibleOS(requiredOSVersion: SemanticVersion, release: UpdateReleaseInfo)
    case downloading(release: UpdateReleaseInfo, progress: UpdateDownloadProgress)
    case verifying(release: UpdateReleaseInfo)
    case readyToInstall(release: UpdateReleaseInfo, downloadedFileURL: URL, verifiedSHA256: String)
    case installing(release: UpdateReleaseInfo)
    case manualInstallRequired(release: UpdateReleaseInfo, downloadedFileURL: URL, message: String)
    case failed(message: String, release: UpdateReleaseInfo?, downloadPageURL: URL?)

    public var availableRelease: UpdateReleaseInfo? {
        switch self {
        case .updateAvailable(let release),
             .downloading(let release, _),
             .verifying(let release),
             .readyToInstall(let release, _, _),
             .installing(let release),
             .manualInstallRequired(let release, _, _):
            return release
        case .incompatibleOS(_, let release):
            return release
        case .failed(_, let release, _):
            return release
        case .idle, .checking, .upToDate, .comingSoon:
            return nil
        }
    }

    public var hasActionableUpdate: Bool {
        switch self {
        case .updateAvailable, .downloading, .verifying, .readyToInstall, .installing, .manualInstallRequired:
            return true
        case .idle, .checking, .upToDate, .comingSoon, .incompatibleOS, .failed:
            return false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    public var isReadyToInstall: Bool {
        if case .readyToInstall = self {
            return true
        }
        return false
    }
}

// MARK: - Persistent Feed Cache (ETag + Manifest JSON across restarts)

public struct PersistedUpdateFeedCache: Codable, Equatable, Sendable {
    public let feedURL: String
    public let etag: String?
    public let manifestJSON: Data
    public let savedAt: Date

    public init(feedURL: String, etag: String?, manifestJSON: Data, savedAt: Date = Date()) {
        self.feedURL = feedURL
        self.etag = etag
        self.manifestJSON = manifestJSON
        self.savedAt = savedAt
    }
}

public protocol UpdateFeedCacheStore: Sendable {
    func load() -> PersistedUpdateFeedCache?
    func save(_ cache: PersistedUpdateFeedCache)
    func clear()
}

public final class UserDefaultsUpdateFeedCacheStore: UpdateFeedCacheStore, @unchecked Sendable {
    public static let defaultStorageKey = "app.velacloud.velashot.updater.feedCache.v1"

    private let userDefaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        key: String = UserDefaultsUpdateFeedCacheStore.defaultStorageKey
    ) {
        self.userDefaults = userDefaults
        self.key = key
    }

    public func load() -> PersistedUpdateFeedCache? {
        lock.lock()
        defer { lock.unlock() }
        guard let raw = userDefaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(PersistedUpdateFeedCache.self, from: raw)
    }

    public func save(_ cache: PersistedUpdateFeedCache) {
        lock.lock()
        defer { lock.unlock() }
        guard let encoded = try? JSONEncoder().encode(cache) else { return }
        userDefaults.set(encoded, forKey: key)
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        userDefaults.removeObject(forKey: key)
    }
}

public final class InMemoryUpdateFeedCacheStore: UpdateFeedCacheStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entry: PersistedUpdateFeedCache?

    public init(initial: PersistedUpdateFeedCache? = nil) {
        self.entry = initial
    }

    public func load() -> PersistedUpdateFeedCache? {
        lock.lock()
        defer { lock.unlock() }
        return entry
    }

    public func save(_ cache: PersistedUpdateFeedCache) {
        lock.lock()
        entry = cache
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        entry = nil
        lock.unlock()
    }
}

// MARK: - Persistent Updater Preferences (Skipped Version, Last Check Timestamp, Interval)

public struct UpdatePreferences: Codable, Equatable, Sendable {
    public var skippedUpdateVersion: String?
    public var lastUpdateCheckAt: Date?
    public var checkIntervalHours: Int

    public init(
        skippedUpdateVersion: String? = nil,
        lastUpdateCheckAt: Date? = nil,
        checkIntervalHours: Int = UpdateConstants.defaultCheckIntervalHours
    ) {
        self.skippedUpdateVersion = skippedUpdateVersion
        self.lastUpdateCheckAt = lastUpdateCheckAt
        self.checkIntervalHours = Self.normalizedCheckIntervalHours(checkIntervalHours)
    }

    private enum CodingKeys: String, CodingKey {
        case skippedUpdateVersion
        case lastUpdateCheckAt
        case checkIntervalHours
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.skippedUpdateVersion = try container.decodeIfPresent(String.self, forKey: .skippedUpdateVersion)
        self.lastUpdateCheckAt = try container.decodeIfPresent(Date.self, forKey: .lastUpdateCheckAt)
        let rawInterval = try container.decodeIfPresent(Int.self, forKey: .checkIntervalHours)
            ?? UpdateConstants.defaultCheckIntervalHours
        self.checkIntervalHours = Self.normalizedCheckIntervalHours(rawInterval)
    }

    public static func normalizedCheckIntervalHours(_ hours: Int) -> Int {
        guard hours > 0 else { return UpdateConstants.defaultCheckIntervalHours }
        return min(max(hours, 1), 24 * 30)
    }
}

public protocol UpdatePreferencesStore: Sendable {
    func load() -> UpdatePreferences
    func save(_ preferences: UpdatePreferences)
    func update(_ mutate: (inout UpdatePreferences) -> Void)
    func clear()
}

public extension UpdatePreferencesStore {
    func update(_ mutate: (inout UpdatePreferences) -> Void) {
        var current = load()
        mutate(&current)
        current.checkIntervalHours = UpdatePreferences.normalizedCheckIntervalHours(current.checkIntervalHours)
        save(current)
    }
}

public final class UserDefaultsUpdatePreferencesStore: UpdatePreferencesStore, @unchecked Sendable {
    public static let defaultStorageKey = "app.velacloud.velashot.updater.preferences.v1"

    private let userDefaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        key: String = UserDefaultsUpdatePreferencesStore.defaultStorageKey
    ) {
        self.userDefaults = userDefaults
        self.key = key
    }

    public func load() -> UpdatePreferences {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    public func save(_ preferences: UpdatePreferences) {
        lock.lock()
        defer { lock.unlock() }
        saveUnlocked(preferences)
    }

    public func update(_ mutate: (inout UpdatePreferences) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        var current = loadUnlocked()
        mutate(&current)
        current.checkIntervalHours = UpdatePreferences.normalizedCheckIntervalHours(current.checkIntervalHours)
        saveUnlocked(current)
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        userDefaults.removeObject(forKey: key)
    }

    private func loadUnlocked() -> UpdatePreferences {
        guard let raw = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(UpdatePreferences.self, from: raw)
        else {
            return UpdatePreferences()
        }
        return decoded
    }

    private func saveUnlocked(_ preferences: UpdatePreferences) {
        var normalized = preferences
        normalized.checkIntervalHours = UpdatePreferences.normalizedCheckIntervalHours(normalized.checkIntervalHours)
        guard let encoded = try? JSONEncoder().encode(normalized) else { return }
        userDefaults.set(encoded, forKey: key)
    }
}

public final class InMemoryUpdatePreferencesStore: UpdatePreferencesStore, @unchecked Sendable {
    private let lock = NSLock()
    private var preferences: UpdatePreferences

    public init(initial: UpdatePreferences = UpdatePreferences()) {
        self.preferences = initial
    }

    public func load() -> UpdatePreferences {
        lock.lock()
        defer { lock.unlock() }
        return preferences
    }

    public func save(_ preferences: UpdatePreferences) {
        lock.lock()
        var normalized = preferences
        normalized.checkIntervalHours = UpdatePreferences.normalizedCheckIntervalHours(normalized.checkIntervalHours)
        self.preferences = normalized
        lock.unlock()
    }

    public func update(_ mutate: (inout UpdatePreferences) -> Void) {
        lock.lock()
        mutate(&preferences)
        preferences.checkIntervalHours = UpdatePreferences.normalizedCheckIntervalHours(preferences.checkIntervalHours)
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        preferences = UpdatePreferences()
        lock.unlock()
    }
}

// MARK: - Headless Update State Machine / Controller (Pure Foundation)

public enum UpdateLogLevel: String, Equatable, Sendable {
    case info
    case warning
    case error
}

public enum UpdateErrorContext: Equatable, Sendable {
    case check
    case download
    case install
}

/// Headless, pure-Foundation update lifecycle controller responsible for in-flight check deduplication,
/// persistent ETag/manifest caching (`304 Not Modified` across restarts), skipped-version recovery,
/// `.readyToInstall` preservation, and streaming download state transitions.
@MainActor
public final class UpdateStateMachine {
    public private(set) var state: UpdateState = .idle {
        didSet {
            if state != oldValue {
                onStateChanged?(state)
            }
        }
    }

    public private(set) var lastCheckedAt: Date? {
        didSet {
            if lastCheckedAt != oldValue {
                onLastCheckedChanged?(lastCheckedAt)
            }
        }
    }

    public var skippedUpdateVersion: String? {
        preferencesStore.load().skippedUpdateVersion
    }

    public var checkIntervalHours: Int {
        preferencesStore.load().checkIntervalHours
    }

    public var onStateChanged: ((UpdateState) -> Void)?
    public var onLastCheckedChanged: ((Date?) -> Void)?
    public var onSkippedVersionChanged: ((String?) -> Void)?
    public var onCheckFinished: ((Bool) -> Void)?

    private let feedClient: UpdateFeedClient
    private let cacheStore: UpdateFeedCacheStore
    private let preferencesStore: UpdatePreferencesStore
    private let languageProvider: () -> String
    private let currentVersionProvider: () -> SemanticVersion
    private let currentBuildProvider: () -> Int
    private let currentOSVersionProvider: () -> SemanticVersion
    private let architectureProvider: () -> UpdateArchitecture
    private let feedURLProvider: () throws -> URL
    private let logHandler: @Sendable (_ level: UpdateLogLevel, _ category: String, _ message: String) -> Void
    private let errorFormatter: (Error, String) -> String
    private let contextualErrorFormatter: ((Error, UpdateErrorContext, String) -> String)?

    private var activeCheckTask: Task<Bool, Never>?
    private var promoteInFlightToUserInitiated = false
    private var activeDownloadTask: Task<Void, Never>?

    // In-memory mirror of persisted (feedURL, etag, manifest) cache
    private var cachedFeedURL: URL?
    private var cachedETag: String?
    private var cachedManifest: UpdateManifest?

    public init(
        feedClient: UpdateFeedClient = UpdateFeedClient(),
        cacheStore: UpdateFeedCacheStore = UserDefaultsUpdateFeedCacheStore(),
        preferencesStore: UpdatePreferencesStore = UserDefaultsUpdatePreferencesStore(),
        languageProvider: @escaping () -> String = { Locale.preferredLanguages.first ?? "zh-Hans" },
        currentVersionProvider: @escaping () -> SemanticVersion,
        currentBuildProvider: @escaping () -> Int,
        currentOSVersionProvider: @escaping () -> SemanticVersion = { .currentMacOSVersion },
        architectureProvider: @escaping () -> UpdateArchitecture = { .current },
        feedURLProvider: @escaping () throws -> URL = { try UpdateSecurityValidator.resolveFeedURL() },
        logHandler: @escaping @Sendable (_ level: UpdateLogLevel, _ category: String, _ message: String) -> Void = { _, _, _ in },
        errorFormatter: @escaping (Error, String) -> String = { error, _ in String(describing: error) },
        contextualErrorFormatter: ((Error, UpdateErrorContext, String) -> String)? = nil
    ) {
        self.feedClient = feedClient
        self.cacheStore = cacheStore
        self.preferencesStore = preferencesStore
        self.languageProvider = languageProvider
        self.currentVersionProvider = currentVersionProvider
        self.currentBuildProvider = currentBuildProvider
        self.currentOSVersionProvider = currentOSVersionProvider
        self.architectureProvider = architectureProvider
        self.feedURLProvider = feedURLProvider
        self.logHandler = logHandler
        self.errorFormatter = errorFormatter
        self.contextualErrorFormatter = contextualErrorFormatter
        self.lastCheckedAt = preferencesStore.load().lastUpdateCheckAt
    }

    private func formatError(_ error: Error, context: UpdateErrorContext, language: String) -> String {
        contextualErrorFormatter?(error, context, language) ?? errorFormatter(error, language)
    }

    private func recordLog(level: UpdateLogLevel, message: String) {
        logHandler(level, "updater", message)
    }

    public func syncLastCheckedAtFromPreferences() {
        lastCheckedAt = preferencesStore.load().lastUpdateCheckAt
    }

    public func setCheckIntervalHours(_ hours: Int) {
        preferencesStore.update {
            $0.checkIntervalHours = UpdatePreferences.normalizedCheckIntervalHours(hours)
        }
    }

    public func cancelAll() {
        activeCheckTask?.cancel()
        activeCheckTask = nil
        promoteInFlightToUserInitiated = false
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
    }

    public func transitionState(to newState: UpdateState) {
        state = newState
    }

    // MARK: - Check for Updates (In-Flight Deduplication + .readyToInstall Preservation)

    @discardableResult
    public func checkForUpdates(userInitiated: Bool, force: Bool = false) -> Task<Bool, Never>? {
        // Never interrupt active download, verification, installation, or an already verified download.
        switch state {
        case .downloading, .verifying, .installing:
            return nil
        case .readyToInstall:
            if !force {
                return nil
            }
        default:
            break
        }

        if let existingTask = activeCheckTask {
            if userInitiated {
                promoteInFlightToUserInitiated = true
                state = .checking
            }
            return existingTask
        }

        promoteInFlightToUserInitiated = userInitiated
        if userInitiated {
            state = .checking
        }

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            let succeeded = await self.performCheck()
            self.activeCheckTask = nil
            self.promoteInFlightToUserInitiated = false
            self.onCheckFinished?(succeeded)
            return succeeded
        }
        activeCheckTask = task
        return task
    }

    private func performCheck() async -> Bool {
        let lang = languageProvider()
        let currentVersion = currentVersionProvider()
        let currentBuild = currentBuildProvider()
        let currentOS = currentOSVersionProvider()
        let arch = architectureProvider()
        let userAgent = "VelaShot/\(currentVersion) (macOS; \(arch.rawValue))"

        let feedURL: URL
        do {
            feedURL = try feedURLProvider()
        } catch {
            let isManual = promoteInFlightToUserInitiated
            recordLog(level: .error, message: "Invalid update feed URL rejected")
            if isManual {
                state = .failed(
                    message: formatError(error, context: .check, language: lang),
                    release: nil,
                    downloadPageURL: URL(string: UpdateConstants.defaultDownloadPageURLString)
                )
            }
            return false
        }

        hydrateCache(for: feedURL)

        do {
            var response = try await feedClient.fetchManifest(
                from: feedURL,
                etag: cachedETag,
                userAgent: userAgent
            )

            // Guard against 304 Not Modified without a valid cached manifest.
            if case .notModified = response, cachedManifest == nil {
                invalidateCache(for: feedURL)
                response = try await feedClient.fetchManifest(
                    from: feedURL,
                    etag: nil,
                    userAgent: userAgent
                )
            }

            let manifest: UpdateManifest
            switch response {
            case .updated(let decoded, let newETag):
                manifest = decoded
                persistCache(feedURL: feedURL, etag: newETag, manifest: decoded)
            case .notModified(let newETag):
                guard let cached = cachedManifest else {
                    throw UpdateError.malformedManifest("Unexpected 304 Not Modified without cached manifest")
                }
                if let newETag, newETag != cachedETag {
                    persistCache(feedURL: feedURL, etag: newETag, manifest: cached)
                }
                manifest = cached
            }

            let checkedAt = Date()
            lastCheckedAt = checkedAt
            preferencesStore.update { $0.lastUpdateCheckAt = checkedAt }

            let isManual = promoteInFlightToUserInitiated
            let prefs = preferencesStore.load()
            let decision = try UpdateEvaluator.evaluate(
                manifest: manifest,
                feedURL: feedURL,
                currentVersion: currentVersion,
                currentBuild: currentBuild,
                currentOSVersion: currentOS,
                architecture: arch,
                skippedVersion: prefs.skippedUpdateVersion,
                respectSkippedVersion: !isManual
            )

            applyDecision(decision, checkedAt: checkedAt, isManual: isManual, currentVersion: currentVersion)
            return true
        } catch {
            if case UpdateError.cancelled = error {
                if promoteInFlightToUserInitiated {
                    state = .idle
                }
                return false
            }
            let redactedError = UpdateSwapHelper.redactHomePaths(in: String(describing: error))
            recordLog(level: .warning, message: "Update check failed: \(redactedError)")
            if promoteInFlightToUserInitiated {
                state = .failed(
                    message: formatError(error, context: .check, language: lang),
                    release: nil,
                    downloadPageURL: URL(string: UpdateConstants.defaultDownloadPageURLString)
                )
            }
            return false
        }
    }

    private func applyDecision(
        _ decision: UpdateCheckDecision,
        checkedAt: Date,
        isManual: Bool,
        currentVersion: SemanticVersion
    ) {
        switch decision {
        case .upToDate:
            recordLog(level: .info, message: "Update check: up to date (\(currentVersion))")
            if isManual || !state.hasActionableUpdate {
                state = .upToDate(checkedAt: checkedAt)
            }

        case .comingSoon(let info):
            recordLog(level: .info, message: "Update check: coming soon (v\(info.version))")
            if isManual {
                state = .comingSoon(info)
            } else if !state.hasActionableUpdate {
                state = .idle
            }

        case .skipped(let release):
            recordLog(level: .info, message: "Update v\(release.version) skipped by user preference")
            if !state.hasActionableUpdate {
                state = .idle
            }

        case .incompatibleOS(let requiredOS, let release):
            recordLog(level: .info, message: "Update v\(release.version) requires macOS \(requiredOS)")
            if isManual {
                state = .incompatibleOS(requiredOSVersion: requiredOS, release: release)
            }

        case .updateAvailable(let release):
            recordLog(level: .info, message: "Update available: v\(release.version) (\(release.platformKey))")
            state = .updateAvailable(release)
        }
    }

    // MARK: - Download Lifecycle

    @discardableResult
    public func downloadUpdate(
        destinationDirectory: URL,
        sha256Hasher: @escaping @Sendable (URL) throws -> String
    ) -> Task<Void, Never>? {
        let targetRelease: UpdateReleaseInfo?
        switch state {
        case .updateAvailable(let release):
            targetRelease = release
        case .failed(_, let release, _):
            targetRelease = release
        default:
            targetRelease = nil
        }

        guard let release = targetRelease else { return nil }
        guard activeDownloadTask == nil else { return activeDownloadTask }

        let lang = languageProvider()
        let currentVersion = currentVersionProvider()
        let arch = architectureProvider()
        let userAgent = "VelaShot/\(currentVersion) (macOS; \(arch.rawValue))"

        let feedURL: URL
        do {
            feedURL = try feedURLProvider()
        } catch {
            state = .failed(
                message: formatError(error, context: .download, language: lang),
                release: release,
                downloadPageURL: release.downloadPageURL
            )
            return nil
        }

        let initialProgress = UpdateDownloadProgress(bytesReceived: 0, totalBytes: release.sizeBytes)
        state = .downloading(release: release, progress: initialProgress)

        let client = feedClient
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeDownloadTask = nil }

            do {
                let result = try await client.downloadArtifact(
                    from: release.downloadURL,
                    feedURL: feedURL,
                    expectedSHA256: release.sha256,
                    expectedSizeBytes: release.sizeBytes,
                    destinationDirectory: destinationDirectory,
                    suggestedFilename: release.suggestedFilename,
                    userAgent: userAgent,
                    sha256Hasher: { [weak self] fileURL in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if case .downloading(let current, _) = self.state, current == release {
                                self.state = .verifying(release: release)
                            }
                        }
                        return try sha256Hasher(fileURL)
                    },
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if case .downloading(let current, _) = self.state, current == release {
                                self.state = .downloading(release: release, progress: progress)
                            }
                        }
                    }
                )

                self.recordLog(
                    level: .info,
                    message: "Update v\(release.version) downloaded and SHA-256 verified (\(release.sha256ShortPrefix)...)"
                )
                self.state = .readyToInstall(
                    release: release,
                    downloadedFileURL: result.fileURL,
                    verifiedSHA256: result.verifiedSHA256
                )
            } catch {
                if case UpdateError.cancelled = error {
                    self.state = .updateAvailable(release)
                    return
                }
                let redactedError = UpdateSwapHelper.redactHomePaths(in: String(describing: error))
                self.recordLog(
                    level: .error,
                    message: "Update download/verification failed for v\(release.version): \(redactedError)"
                )
                self.state = .failed(
                    message: self.formatError(error, context: .download, language: lang),
                    release: release,
                    downloadPageURL: release.downloadPageURL
                )
            }
        }
        activeDownloadTask = task
        return task
    }

    public func cancelDownload() {
        guard let task = activeDownloadTask else { return }
        let release = state.availableRelease
        task.cancel()
        activeDownloadTask = nil
        if let release {
            state = .updateAvailable(release)
        } else {
            state = .idle
        }
    }

    // MARK: - Skip / Unskip (Immediate Re-Evaluation of Cached Manifest)

    public func skipUpdate(_ release: UpdateReleaseInfo) {
        guard !release.mandatory else { return }
        let token = release.skippedToken
        preferencesStore.update { $0.skippedUpdateVersion = token }
        onSkippedVersionChanged?(token)
        if cachedManifest == nil {
            cachedManifest = release.manifest
            if let feedURL = try? feedURLProvider() {
                cachedFeedURL = feedURL
            }
        }
        recordLog(level: .info, message: "Skipped update v\(release.version) (\(token))")
        state = .idle
    }

    public func clearSkippedVersion() {
        preferencesStore.update { $0.skippedUpdateVersion = nil }
        onSkippedVersionChanged?(nil)

        // Preserve any active download / verification / ready-to-install / install state.
        switch state {
        case .downloading, .verifying, .readyToInstall, .installing:
            return
        default:
            break
        }

        guard let feedURL = try? feedURLProvider() else { return }
        hydrateCache(for: feedURL)
        guard let manifest = cachedManifest else { return }

        let currentVersion = currentVersionProvider()
        let currentBuild = currentBuildProvider()
        let currentOS = currentOSVersionProvider()
        let arch = architectureProvider()

        guard let decision = try? UpdateEvaluator.evaluate(
            manifest: manifest,
            feedURL: feedURL,
            currentVersion: currentVersion,
            currentBuild: currentBuild,
            currentOSVersion: currentOS,
            architecture: arch,
            skippedVersion: nil,
            respectSkippedVersion: false
        ) else {
            return
        }

        applyDecision(
            decision,
            checkedAt: lastCheckedAt ?? Date(),
            isManual: true,
            currentVersion: currentVersion
        )
    }

    // MARK: - Cache Persistence Helpers

    private func hydrateCache(for feedURL: URL) {
        if cachedFeedURL == feedURL, cachedManifest != nil {
            return
        }
        if cachedFeedURL != nil && cachedFeedURL != feedURL {
            invalidateCache(for: feedURL)
            return
        }

        if let persisted = cacheStore.load() {
            if persisted.feedURL == feedURL.absoluteString,
               let decoded = try? JSONDecoder().decode(UpdateManifest.self, from: persisted.manifestJSON)
            {
                cachedFeedURL = feedURL
                cachedETag = persisted.etag
                cachedManifest = decoded
                return
            } else {
                // Feed URL changed or persisted JSON corrupted -> invalidate ETag immediately.
                cacheStore.clear()
            }
        }

        cachedFeedURL = feedURL
        cachedETag = nil
        cachedManifest = nil
    }

    private func persistCache(feedURL: URL, etag: String?, manifest: UpdateManifest) {
        cachedFeedURL = feedURL
        cachedETag = etag
        cachedManifest = manifest
        if let manifestJSON = try? JSONEncoder().encode(manifest) {
            cacheStore.save(
                PersistedUpdateFeedCache(
                    feedURL: feedURL.absoluteString,
                    etag: etag,
                    manifestJSON: manifestJSON
                )
            )
        }
    }

    private func invalidateCache(for feedURL: URL) {
        cachedFeedURL = feedURL
        cachedETag = nil
        cachedManifest = nil
        cacheStore.clear()
    }
}
