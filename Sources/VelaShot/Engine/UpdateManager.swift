import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import VelaShotCore

/// Manages VelaShot auto-update checks, deferred timer scheduling, persistent ETag caching,
/// streaming artifact downloads, CryptoKit SHA-256 verification, code-signature parity validation,
/// and atomic same-volume `.app` replacement with rollback and relaunch.
@MainActor
public final class UpdateManager: ObservableObject {
    private static let launchDeferralSeconds: TimeInterval = 12.0
    private static let failureRetryBackoffSeconds: TimeInterval = 3600.0
    private static let timerLeewaySeconds: TimeInterval = 60.0
    private nonisolated static let subprocessTimeoutSeconds: TimeInterval = 120.0
    private nonisolated static let detachTimeoutSeconds: TimeInterval = 30.0
    private nonisolated static let maxCapturedOutputBytes: Int = 1024 * 1024

    @Published public private(set) var state: UpdateState = .idle
    @Published public private(set) var lastCheckedAt: Date?
    @Published public private(set) var skippedUpdateVersion: String?
    @Published public private(set) var checkIntervalHours: Int
    @Published public private(set) var actionNotice: String?

    private let stateMachine: UpdateStateMachine
    private let logRing: MemoryLogRing
    private let configProvider: () -> ShotConfig

    private var scheduledTimer: Timer?
    private var activeInstallTask: Task<Void, Never>?
    private var lastDownloadedPackage: (release: UpdateReleaseInfo, fileURL: URL)?

    public init(
        feedClient: UpdateFeedClient = UpdateFeedClient(),
        cacheStore: UpdateFeedCacheStore = UserDefaultsUpdateFeedCacheStore(),
        preferencesStore: UpdatePreferencesStore = UserDefaultsUpdatePreferencesStore(),
        logRing: MemoryLogRing,
        configProvider: @escaping () -> ShotConfig,
        currentVersionProvider: @escaping () -> SemanticVersion,
        currentBuildProvider: @escaping () -> Int
    ) {
        self.logRing = logRing
        self.configProvider = configProvider

        let initialPrefs = preferencesStore.load()
        self.lastCheckedAt = initialPrefs.lastUpdateCheckAt
        self.skippedUpdateVersion = initialPrefs.skippedUpdateVersion
        self.checkIntervalHours = initialPrefs.checkIntervalHours

        let languageResolver: () -> String = {
            L10n.resolvedLanguageCode(override: configProvider().languageOverride)
        }

        self.stateMachine = UpdateStateMachine(
            feedClient: feedClient,
            cacheStore: cacheStore,
            preferencesStore: preferencesStore,
            languageProvider: languageResolver,
            currentVersionProvider: currentVersionProvider,
            currentBuildProvider: currentBuildProvider,
            logHandler: { level, category, message in
                let mapped: LogLevel
                switch level {
                case .info: mapped = .info
                case .warning: mapped = .warning
                case .error: mapped = .error
                }
                logRing.log(mapped, category: category, message)
            },
            errorFormatter: { error, language in
                Self.localizedErrorMessage(error, context: .check, language: language)
            },
            contextualErrorFormatter: { error, context, language in
                Self.localizedErrorMessage(error, context: context, language: language)
            }
        )

        self.stateMachine.onStateChanged = { [weak self] newState in
            guard let self else { return }
            self.state = newState
            self.actionNotice = nil
            switch newState {
            case .readyToInstall(let release, let fileURL, _),
                 .manualInstallRequired(let release, let fileURL, _):
                self.lastDownloadedPackage = (release, fileURL)
            default:
                break
            }
        }

        self.stateMachine.onLastCheckedChanged = { [weak self] newDate in
            self?.lastCheckedAt = newDate
        }

        self.stateMachine.onSkippedVersionChanged = { [weak self] skipped in
            self?.skippedUpdateVersion = skipped
        }

        self.stateMachine.onCheckFinished = { [weak self] succeeded in
            guard let self else { return }
            let intervalSeconds = TimeInterval(
                UpdatePreferences.normalizedCheckIntervalHours(self.stateMachine.checkIntervalHours)
            ) * 3600.0
            let nextMinDelay = succeeded
                ? intervalSeconds
                : min(intervalSeconds, Self.failureRetryBackoffSeconds)
            self.scheduleNextAutoCheck(minimumDelay: nextMinDelay)
        }
    }

    // MARK: - Lifecycle & Deferred Auto-Check Scheduling (Zero Idle Polling)

    public func start() {
        stateMachine.syncLastCheckedAtFromPreferences()
        lastCheckedAt = stateMachine.lastCheckedAt
        skippedUpdateVersion = stateMachine.skippedUpdateVersion
        checkIntervalHours = stateMachine.checkIntervalHours
        scheduleNextAutoCheck(minimumDelay: Self.launchDeferralSeconds)
        Task.detached(priority: .utility) {
            Self.pruneStaleStagingDirectories()
        }
    }

    public func stop() {
        invalidateScheduledTimer()
        activeInstallTask?.cancel()
        activeInstallTask = nil
        stateMachine.cancelAll()
    }

    public func rescheduleAutoCheck() {
        scheduleNextAutoCheck(minimumDelay: Self.launchDeferralSeconds)
    }

    public func setCheckIntervalHours(_ hours: Int) {
        let normalized = UpdatePreferences.normalizedCheckIntervalHours(hours)
        stateMachine.setCheckIntervalHours(normalized)
        checkIntervalHours = normalized
        scheduleNextAutoCheck(minimumDelay: Self.launchDeferralSeconds)
    }

    private func scheduleNextAutoCheck(minimumDelay: TimeInterval) {
        invalidateScheduledTimer()

        let config = configProvider()
        guard config.autoCheckForUpdates else { return }

        let intervalSeconds = TimeInterval(
            UpdatePreferences.normalizedCheckIntervalHours(stateMachine.checkIntervalHours)
        ) * 3600.0
        let now = Date()
        let delay: TimeInterval

        if let lastCheck = stateMachine.lastCheckedAt {
            let elapsed = now.timeIntervalSince(lastCheck)
            if elapsed >= intervalSeconds {
                delay = minimumDelay
            } else {
                delay = max(minimumDelay, intervalSeconds - elapsed)
            }
        } else {
            delay = minimumDelay
        }

        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.scheduledTimer = nil
                guard self.configProvider().autoCheckForUpdates else { return }
                self.checkForUpdates(userInitiated: false)
            }
        }
        timer.tolerance = min(Self.timerLeewaySeconds, max(1.0, delay * 0.1))
        RunLoop.main.add(timer, forMode: .common)
        scheduledTimer = timer
    }

    private func invalidateScheduledTimer() {
        scheduledTimer?.invalidate()
        scheduledTimer = nil
    }

    // MARK: - Check & Download Actions

    public func checkForUpdates(userInitiated: Bool, force: Bool = false) {
        _ = stateMachine.checkForUpdates(userInitiated: userInitiated, force: force)
    }

    public func downloadUpdate() {
        let destinationDir = Self.updatesCacheDirectory()
        _ = stateMachine.downloadUpdate(
            destinationDirectory: destinationDir,
            sha256Hasher: { fileURL in
                try Self.computeFileSHA256(at: fileURL)
            }
        )
    }

    public func cancelDownload() {
        stateMachine.cancelDownload()
    }

    // MARK: - User Actions (Skip / Unskip / Download Page / Reveal)

    public func skipUpdate(_ release: UpdateReleaseInfo) {
        stateMachine.skipUpdate(release)
    }

    public func clearSkippedVersion() {
        stateMachine.clearSkippedVersion()
    }

    public var revealableDownloadedPackageURL: URL? {
        switch state {
        case .readyToInstall(_, let fileURL, _),
             .manualInstallRequired(_, let fileURL, _):
            return FileManager.default.fileExists(atPath: fileURL.path) ? fileURL : nil
        case .failed(_, let release?, _):
            return existingDownloadedPackageURL(for: release)
        default:
            return nil
        }
    }

    private func existingDownloadedPackageURL(for release: UpdateReleaseInfo) -> URL? {
        if let cached = lastDownloadedPackage,
           cached.release == release,
           FileManager.default.fileExists(atPath: cached.fileURL.path)
        {
            return cached.fileURL
        }
        let candidate = Self.updatesCacheDirectory()
            .appendingPathComponent(release.suggestedFilename, isDirectory: false)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private func showActionNotice(_ message: String) {
        actionNotice = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.actionNotice == message {
                self?.actionNotice = nil
            }
        }
    }

    @discardableResult
    public func openDownloadPage(url overrideURL: URL? = nil) -> Bool {
        let lang = L10n.resolvedLanguageCode(override: configProvider().languageOverride)
        let candidate = overrideURL
            ?? state.availableRelease?.downloadPageURL
            ?? URL(string: UpdateConstants.defaultDownloadPageURLString)
        guard let url = candidate,
              UpdateSecurityValidator.isAllowedWebPageURL(url),
              NSWorkspace.shared.open(url)
        else {
            logRing.warning("Failed to open update download page", category: "updater")
            showActionNotice(
                L10n.pick(
                    zh: "无法打开下载页面，请稍后手动访问 velacloud.app。",
                    en: "Could not open the download page. Please visit velacloud.app manually.",
                    languageOverride: lang
                )
            )
            return false
        }
        actionNotice = nil
        return true
    }

    @discardableResult
    public func revealDownloadedPackage() -> Bool {
        guard let fileURL = revealableDownloadedPackageURL else {
            let lang = L10n.resolvedLanguageCode(override: configProvider().languageOverride)
            logRing.warning("Downloaded update package no longer exists for Finder reveal", category: "updater")
            showActionNotice(
                L10n.pick(
                    zh: "已下载的安装包不存在，请重新下载。",
                    en: "The downloaded package is no longer available. Please download it again.",
                    languageOverride: lang
                )
            )
            return false
        }
        actionNotice = nil
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        return true
    }

    // MARK: - Safe macOS Install & Relaunch Flow

    public func installAndRelaunch() {
        guard case .readyToInstall(let release, let downloadedFileURL, let verifiedSHA256) = state else {
            return
        }

        let lang = L10n.resolvedLanguageCode(override: configProvider().languageOverride)
        let runningBundleURL = Bundle.main.bundleURL
        let targetStatus = UpdateBundleValidator.inspectInstallTarget(bundleURL: runningBundleURL)

        switch targetStatus {
        case .notAppBundle:
            NSWorkspace.shared.activateFileViewerSelecting([downloadedFileURL])
            stateMachine.transitionState(
                to: .manualInstallRequired(
                    release: release,
                    downloadedFileURL: downloadedFileURL,
                    message: L10n.pick(
                        zh: "当前以开发二进制运行，无法原地替换应用。已在 Finder 中打开已校验的安装包，请手动安装。",
                        en: "Running from a development binary; in-place replacement is unavailable. The verified installer has been revealed in Finder.",
                        languageOverride: lang
                    )
                )
            )
            return

        case .translocated, .readOnlyLocation:
            NSWorkspace.shared.activateFileViewerSelecting([downloadedFileURL])
            stateMachine.transitionState(
                to: .manualInstallRequired(
                    release: release,
                    downloadedFileURL: downloadedFileURL,
                    message: L10n.pick(
                        zh: "当前应用位于只读目录或系统隔离路径，无法原地替换。已在 Finder 中定位已校验的安装包，请打开安装包并将 VelaShot.app 拖入「应用程序」覆盖安装。",
                        en: "This app is running from a read-only or translocated location. The verified package has been revealed in Finder — drag VelaShot.app into Applications to update.",
                        languageOverride: lang
                    )
                )
            )
            return

        case .writableAppBundle(let targetAppURL):
            stateMachine.transitionState(to: .installing(release: release))
            let parentPID = ProcessInfo.processInfo.processIdentifier

            activeInstallTask?.cancel()
            activeInstallTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.activeInstallTask = nil }
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.stageVerifyAndSpawnSwapHelper(
                            release: release,
                            downloadedFileURL: downloadedFileURL,
                            expectedSHA256: verifiedSHA256,
                            targetAppURL: targetAppURL,
                            runningBundleURL: runningBundleURL,
                            parentPID: parentPID
                        )
                    }.value

                    guard !Task.isCancelled else { return }

                    self.logRing.info(
                        "Pre-staged v\(release.version) and launched atomic swap helper; terminating for relaunch",
                        category: "updater"
                    )
                    await Self.terminateApplicationForUpdateRelaunch()
                } catch is CancellationError {
                    self.logRing.info("Update installation cancelled during shutdown", category: "updater")
                } catch {
                    if let updateError = error as? UpdateError {
                        switch updateError {
                        case .invalidAppBundle, .checksumMismatch, .downloadSizeMismatch:
                            // Immediately remove rejected/corrupted packages so Finder reveal is never offered.
                            try? FileManager.default.removeItem(at: downloadedFileURL)
                            if self.lastDownloadedPackage?.fileURL == downloadedFileURL {
                                self.lastDownloadedPackage = nil
                            }
                        default:
                            break
                        }
                    }

                    let redactedError = UpdateSwapHelper.redactHomePaths(in: String(describing: error))
                    self.logRing.error(
                        "Install staging failed for v\(release.version): \(redactedError)",
                        category: "updater"
                    )
                    self.stateMachine.transitionState(
                        to: .failed(
                            message: Self.localizedErrorMessage(error, context: .install, language: lang),
                            release: release,
                            downloadPageURL: release.downloadPageURL
                        )
                    )
                }
            }
        }
    }

    // MARK: - Modal-Safe Termination for Update Relaunch

    private static func terminateApplicationForUpdateRelaunch() async {
        // (a) Arm off-main-thread hard exit watchdog before touching AppKit termination.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + UpdateSwapHelper.hardExitWatchdogSeconds
        ) {
            Darwin._exit(0)
        }

        // (b) Dismiss attached sheets and active modal sessions cleanly.
        if closeAttachedSheetsAndModals() {
            let deadline = Date().addingTimeInterval(UpdateSwapHelper.modalDismissTimeoutSeconds)
            while Date() < deadline {
                let hasModal = NSApp.modalWindow != nil
                    || NSApp.windows.contains(where: { $0.attachedSheet != nil })
                if !hasModal { break }
                _ = closeAttachedSheetsAndModals()
                try? await Task.sleep(nanoseconds: UpdateSwapHelper.modalSettleDelayNanoseconds)
            }
            try? await Task.sleep(nanoseconds: UpdateSwapHelper.modalSettleDelayNanoseconds)
        }

        // (c) Schedule `NSApp.terminate(nil)` on the main CFRunLoop so this Task unwinds cleanly.
        let mainRunLoop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainRunLoop, CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated {
                _ = Self.closeAttachedSheetsAndModals()
                NSApp.terminate(nil)

                // If `NSApp.terminate(nil)` returns without exiting, perform direct teardown and exit.
                let appDelegate = (NSApp.delegate as? VelaShotAppDelegate) ?? VelaShotAppDelegate.shared
                appDelegate?.performDirectTerminationTeardown()
                Darwin.exit(0)
            }
        }
        CFRunLoopWakeUp(mainRunLoop)
    }

    @discardableResult
    private static func closeAttachedSheetsAndModals() -> Bool {
        var closedAny = false
        if NSApp.modalWindow != nil {
            NSApp.abortModal()
            closedAny = true
        }
        for window in NSApp.windows {
            var guardCount = 0
            while let sheet = window.attachedSheet, guardCount < 8 {
                guardCount += 1
                closedAny = true
                window.endSheet(sheet, returnCode: .cancel)
                sheet.orderOut(nil)
            }
        }
        return closedAny
    }

    // MARK: - CryptoKit Streaming SHA-256

    /// Computes lowercase hex SHA-256 of a file using streaming 64 KB chunks via `CryptoKit.SHA256`.
    public nonisolated static func computeFileSHA256(at fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 64 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Staging, Extraction, Code-Signature Parity & Atomic Swap Helper

    private nonisolated static func stageVerifyAndSpawnSwapHelper(
        release: UpdateReleaseInfo,
        downloadedFileURL: URL,
        expectedSHA256: String,
        targetAppURL: URL,
        runningBundleURL: URL,
        parentPID: Int32
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: downloadedFileURL.path) else {
            throw UpdateError.installFailed("Downloaded update package no longer exists")
        }

        // Re-verify exact byte size (when declared) and SHA-256 immediately before extracting (TOCTOU defense).
        if let expectedSize = release.sizeBytes, expectedSize > 0 {
            let actualSize = (try? fileManager.attributesOfItem(atPath: downloadedFileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
            guard actualSize == expectedSize else {
                try? fileManager.removeItem(at: downloadedFileURL)
                throw UpdateError.downloadSizeMismatch(expected: expectedSize, actual: actualSize)
            }
        }

        let currentDigest = try computeFileSHA256(at: downloadedFileURL)
        guard UpdateSecurityValidator.verifySHA256Match(expected: expectedSHA256, actual: currentDigest) else {
            try? fileManager.removeItem(at: downloadedFileURL)
            throw UpdateError.checksumMismatch(expected: expectedSHA256, actual: currentDigest)
        }

        let stagingBase = stagingBaseDirectory()
        try fileManager.createDirectory(
            at: stagingBase,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let stagingRoot = stagingBase
            .appendingPathComponent("stage-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: stagingRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let extractDir = stagingRoot.appendingPathComponent("extract", isDirectory: true)
        try fileManager.createDirectory(
            at: extractDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var handedOffToHelper = false
        var preStagedAppURL: URL?
        defer {
            if !handedOffToHelper {
                if let preStagedAppURL {
                    try? fileManager.removeItem(at: preStagedAppURL)
                }
                try? fileManager.removeItem(at: stagingRoot)
            }
        }

        let stagedAppURL: URL
        switch release.packageFormat {
        case .zip:
            let dittoResult = try runProcess(
                executablePath: "/usr/bin/ditto",
                arguments: ["-xk", downloadedFileURL.path, extractDir.path],
                timeoutSeconds: subprocessTimeoutSeconds
            )
            guard dittoResult.exitCode == 0 else {
                throw UpdateError.installFailed("Failed to extract ZIP archive (ditto exit \(dittoResult.exitCode))")
            }
            guard let foundApp = UpdateBundleValidator.findAppBundle(in: extractDir) else {
                try? fileManager.removeItem(at: downloadedFileURL)
                throw UpdateError.invalidAppBundle("No .app bundle found inside ZIP archive")
            }
            stagedAppURL = foundApp

        case .dmg:
            let mountRoot = stagingRoot.appendingPathComponent("mnt", isDirectory: true)
            try fileManager.createDirectory(
                at: mountRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let attachResult = try runProcess(
                executablePath: "/usr/bin/hdiutil",
                arguments: [
                    "attach",
                    "-nobrowse",
                    "-readonly",
                    "-plist",
                    "-mountroot", mountRoot.path,
                    downloadedFileURL.path
                ],
                timeoutSeconds: subprocessTimeoutSeconds
            )
            guard attachResult.exitCode == 0 else {
                throw UpdateError.installFailed("Failed to mount DMG (hdiutil exit \(attachResult.exitCode))")
            }
            guard let mountPoint = parseDMGMountPoint(from: attachResult.stdout) else {
                throw UpdateError.installFailed("Could not locate mounted DMG volume path")
            }
            defer {
                let detach = try? runProcess(
                    executablePath: "/usr/bin/hdiutil",
                    arguments: ["detach", mountPoint, "-quiet"],
                    timeoutSeconds: detachTimeoutSeconds
                )
                if detach?.exitCode != 0 {
                    _ = try? runProcess(
                        executablePath: "/usr/bin/hdiutil",
                        arguments: ["detach", mountPoint, "-force", "-quiet"],
                        timeoutSeconds: detachTimeoutSeconds
                    )
                }
            }

            let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
            guard let mountedApp = UpdateBundleValidator.findAppBundle(in: mountURL) else {
                try? fileManager.removeItem(at: downloadedFileURL)
                throw UpdateError.invalidAppBundle("No .app bundle found inside DMG")
            }
            let copiedApp = extractDir.appendingPathComponent(UpdateConstants.defaultBundleName, isDirectory: true)
            let copyResult = try runProcess(
                executablePath: "/usr/bin/ditto",
                arguments: [mountedApp.path, copiedApp.path],
                timeoutSeconds: subprocessTimeoutSeconds
            )
            guard copyResult.exitCode == 0 else {
                throw UpdateError.installFailed("Failed to copy app from DMG (ditto exit \(copyResult.exitCode))")
            }
            stagedAppURL = copiedApp

        case .unknown:
            throw UpdateError.unsupportedPackageFormat(downloadedFileURL.pathExtension)
        }

        // Fail-closed 1: verify CFBundleIdentifier == "app.velacloud.velashot", strict CFBundleExecutable
        // containment under Contents/MacOS/, and valid Mach-O binary header.
        do {
            _ = try UpdateBundleValidator.validateExtractedAppBundle(
                at: stagedAppURL,
                expectedBundleID: UpdateConstants.expectedBundleIdentifier,
                fileManager: fileManager
            )

            // Fail-closed 2: verify code signature validity via SecStaticCodeCheckValidity and Team ID / leaf cert parity.
            try verifyStagedAppCodeSignature(at: stagedAppURL, against: runningBundleURL)
        } catch let error as UpdateError {
            if case .invalidAppBundle = error {
                try? fileManager.removeItem(at: downloadedFileURL)
            }
            throw error
        }

        try Task.checkCancellation()

        // Pre-stage a verified hidden sibling `.app` directly onto `targetAppURL`'s volume BEFORE
        // quitting so post-exit replacement is an O(1) atomic `mv`.
        let siblingAppURL = UpdateSwapHelper.preStagedSiblingURL(for: targetAppURL)
        preStagedAppURL = siblingAppURL
        let preStageResult = try runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: [stagedAppURL.path, siblingAppURL.path],
            timeoutSeconds: subprocessTimeoutSeconds
        )
        guard preStageResult.exitCode == 0 else {
            throw UpdateError.installFailed("Failed to pre-stage app onto target volume (ditto exit \(preStageResult.exitCode))")
        }
        try? fileManager.removeItem(at: extractDir)

        let helperScriptURL = stagingRoot.appendingPathComponent("apply-update.sh", isDirectory: false)
        try UpdateSwapHelper.atomicSwapHelperScript.write(to: helperScriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helperScriptURL.path)

        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: UpdateSwapHelper.nohupExecutablePath)
        launcher.arguments = UpdateSwapHelper.detachedLauncherArguments(
            helperScriptPath: helperScriptURL.path,
            parentPID: parentPID,
            targetAppPath: targetAppURL.path,
            preStagedAppPath: siblingAppURL.path,
            stagingRootPath: stagingRoot.path,
            downloadedFilePath: downloadedFileURL.path
        )
        launcher.currentDirectoryURL = URL(fileURLWithPath: "/")
        launcher.standardInput = FileHandle.nullDevice
        launcher.standardOutput = FileHandle.nullDevice
        launcher.standardError = FileHandle.nullDevice
        try launcher.run()
        guard launcher.processIdentifier > 0 else {
            throw UpdateError.installFailed("Failed to launch detached update helper")
        }

        handedOffToHelper = true
    }

    // MARK: - Code Signature & Team ID Parity Verification (Security.framework)

    private struct BundleSigningMetadata {
        let staticCode: SecStaticCode
        let isAdHoc: Bool
        let teamIdentifier: String?
        let signingIdentifier: String?
        let leafCertificateSHA256: String?
    }

    private nonisolated static func copySigningMetadata(for bundleURL: URL) -> BundleSigningMetadata? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode
        else {
            return nil
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any]
        else {
            return nil
        }

        let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isAdHoc = (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let rawTeam = (info[kSecCodeInfoTeamIdentifier as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let teamIdentifier = (rawTeam?.isEmpty == false) ? rawTeam : nil
        let signingIdentifier = info[kSecCodeInfoIdentifier as String] as? String

        var leafCertificateSHA256: String?
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leafCert = certs.first
        {
            let certData = SecCertificateCopyData(leafCert) as Data
            let digest = SHA256.hash(data: certData)
            leafCertificateSHA256 = digest.map { String(format: "%02x", $0) }.joined()
        }

        return BundleSigningMetadata(
            staticCode: staticCode,
            isAdHoc: isAdHoc,
            teamIdentifier: teamIdentifier,
            signingIdentifier: signingIdentifier,
            leafCertificateSHA256: leafCertificateSHA256
        )
    }

    private nonisolated static func verifyStagedAppCodeSignature(
        at stagedAppURL: URL,
        against runningBundleURL: URL
    ) throws {
        guard let stagedMeta = copySigningMetadata(for: stagedAppURL) else {
            throw UpdateError.invalidAppBundle("Staged app bundle is missing a readable code signature")
        }

        let strictFlags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let validityStatus = SecStaticCodeCheckValidity(stagedMeta.staticCode, strictFlags, nil)
        guard validityStatus == errSecSuccess else {
            throw UpdateError.invalidAppBundle("Staged app failed code signature validity check (OSStatus \(validityStatus))")
        }

        guard stagedMeta.signingIdentifier == UpdateConstants.expectedBundleIdentifier else {
            let actualID = stagedMeta.signingIdentifier ?? "<missing>"
            throw UpdateError.invalidAppBundle(
                "Staged app signing identifier mismatch: expected \(UpdateConstants.expectedBundleIdentifier), got \(actualID)"
            )
        }

        let isRunningAppBundle = runningBundleURL.pathExtension.lowercased() == "app"
        guard let runningMeta = copySigningMetadata(for: runningBundleURL) else {
            if isRunningAppBundle {
                throw UpdateError.invalidAppBundle("Unable to read code signature metadata of running .app bundle")
            }
            guard !stagedMeta.isAdHoc else {
                throw UpdateError.invalidAppBundle("Refusing ad-hoc update when current bundle signing state is unknown")
            }
            return
        }

        if !runningMeta.isAdHoc {
            guard !stagedMeta.isAdHoc else {
                throw UpdateError.invalidAppBundle("Refusing ad-hoc signed update for a signed installation")
            }

            if let expectedTeamID = runningMeta.teamIdentifier {
                guard stagedMeta.teamIdentifier == expectedTeamID else {
                    let actualTeam = stagedMeta.teamIdentifier ?? "<none>"
                    throw UpdateError.invalidAppBundle("Code signature Team ID mismatch: expected \(expectedTeamID), got \(actualTeam)")
                }

                let isSafeTeamID = !expectedTeamID.isEmpty && expectedTeamID.unicodeScalars.allSatisfy { scalar in
                    (scalar.value >= 48 && scalar.value <= 57)
                        || (scalar.value >= 65 && scalar.value <= 90)
                        || (scalar.value >= 97 && scalar.value <= 122)
                }
                guard isSafeTeamID else {
                    throw UpdateError.invalidAppBundle("Running app has an invalid Team ID format")
                }

                let requirementString = "anchor apple generic and identifier \"\(UpdateConstants.expectedBundleIdentifier)\" and certificate leaf[subject.OU] = \"\(expectedTeamID)\""
                var requirement: SecRequirement?
                let createStatus = SecRequirementCreateWithString(requirementString as CFString, [], &requirement)
                guard createStatus == errSecSuccess, let requirement else {
                    throw UpdateError.invalidAppBundle("Failed to compile Team ID code requirement (OSStatus \(createStatus))")
                }

                let reqStatus = SecStaticCodeCheckValidity(stagedMeta.staticCode, strictFlags, requirement)
                guard reqStatus == errSecSuccess else {
                    throw UpdateError.invalidAppBundle("Staged app failed designated Team ID requirement check (OSStatus \(reqStatus))")
                }
            } else {
                // Local self-signed certificate without an Apple Team ID: require exact leaf cert SHA-256 parity.
                guard let expectedLeafDigest = runningMeta.leafCertificateSHA256,
                      let stagedLeafDigest = stagedMeta.leafCertificateSHA256,
                      UpdateSecurityValidator.verifySHA256Match(expected: expectedLeafDigest, actual: stagedLeafDigest)
                else {
                    throw UpdateError.invalidAppBundle("Code signature leaf certificate digest mismatch against running installation")
                }
            }
        }
    }

    private nonisolated static func parseDMGMountPoint(from plistData: Data) -> String? {
        let xmlData: Data
        if let marker = "<?xml".data(using: .utf8),
           let range = plistData.range(of: marker)
        {
            xmlData = plistData[range.lowerBound...]
        } else {
            xmlData = plistData
        }

        guard let parsed = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil),
              let dict = parsed as? [String: Any],
              let entities = dict["system-entities"] as? [[String: Any]]
        else {
            return nil
        }
        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                return mountPoint
            }
        }
        return nil
    }

    private struct ProcessOutput {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

    private final class PipeDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func store(_ value: Data) {
            lock.lock()
            data = value
            lock.unlock()
        }

        func value() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    private nonisolated static func readPipeCapped(
        _ handle: FileHandle,
        maxBytes: Int = maxCapturedOutputBytes
    ) -> Data {
        defer { try? handle.close() }
        var captured = Data()
        while true {
            let chunk: Data? = autoreleasepool {
                try? handle.read(upToCount: 64 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            let remaining = maxBytes - captured.count
            if remaining > 0 {
                if chunk.count <= remaining {
                    captured.append(chunk)
                } else {
                    captured.append(chunk.prefix(remaining))
                }
            }
        }
        return captured
    }

    private nonisolated static func runProcess(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval = subprocessTimeoutSeconds
    ) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForWriting.close()
            throw error
        }

        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let group = DispatchGroup()
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.store(Self.readPipeCapped(stdoutPipe.fileHandleForReading))
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.store(Self.readPipeCapped(stderrPipe.fileHandleForReading))
            group.leave()
        }

        let waitResult = exitSemaphore.wait(timeout: .now() + max(1.0, timeoutSeconds))
        if waitResult == .timedOut {
            let pid = process.processIdentifier
            if process.isRunning {
                process.terminate()
                if exitSemaphore.wait(timeout: .now() + 2.0) == .timedOut, process.isRunning, pid > 0 {
                    Darwin.kill(pid, SIGKILL)
                    _ = exitSemaphore.wait(timeout: .now() + 2.0)
                }
            }
            _ = group.wait(timeout: .now() + 2.0)
            let toolName = URL(fileURLWithPath: executablePath).lastPathComponent
            throw UpdateError.installFailed("Subprocess \(toolName) timed out after \(Int(timeoutSeconds))s")
        }

        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 5.0)
        return ProcessOutput(exitCode: process.terminationStatus, stdout: outBox.value(), stderr: errBox.value())
    }

    private nonisolated static func updatesCacheDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent(UpdateConstants.expectedBundleIdentifier, isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
    }

    private nonisolated static func stagingBaseDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent(UpdateConstants.expectedBundleIdentifier, isDirectory: true)
            .appendingPathComponent("UpdateStaging", isDirectory: true)
    }

    private nonisolated static func pruneStaleStagingDirectories() {
        let fm = FileManager.default
        let base = stagingBaseDirectory()
        guard let entries = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let cutoff = Date().addingTimeInterval(-60.0)
        for entry in entries where entry.lastPathComponent.hasPrefix("stage-") {
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified > cutoff {
                continue
            }
            try? fm.removeItem(at: entry)
        }
    }

    // MARK: - Bilingual Error Localization

    private nonisolated static func localizedErrorMessage(
        _ error: Error,
        context: UpdateErrorContext = .check,
        language: String
    ) -> String {
        guard let updateError = error as? UpdateError else {
            return error.localizedDescription
        }
        let zh = language.lowercased().hasPrefix("zh")
        switch updateError {
        case .invalidFeedURL:
            return zh ? "更新源地址无效" : "Invalid update feed URL."
        case .insecureURL:
            return zh ? "已拒绝不安全的非 HTTPS 更新地址" : "Rejected insecure non-HTTPS update URL."
        case .untrustedDownloadHost:
            return zh ? "已拒绝不受信任的更新下载域名" : "Rejected untrusted update download host."
        case .tooManyRedirects:
            return zh ? "更新请求重定向次数过多，已中止操作" : "Too many HTTP redirects while checking updates."
        case .unsupportedSchemaVersion:
            return zh ? "更新清单协议版本不受支持，请前往官网手动更新" : "Unsupported update manifest schema; please update manually from the website."
        case .productMismatch:
            return zh ? "更新清单与当前产品不匹配，已中止更新" : "Update manifest product mismatch."
        case .invalidVersion, .malformedManifest:
            return zh ? "更新清单数据格式异常，请稍后重试" : "Malformed update manifest data. Please try again later."
        case .manifestTooLarge:
            return zh ? "更新清单体积超出安全上限，已中止检查" : "Update manifest exceeded safety size limit."
        case .missingDownloadURL:
            return zh ? "更新清单缺少有效的下载地址" : "Update manifest is missing a valid download URL."
        case .invalidChecksumFormat:
            return zh ? "更新清单缺少有效的 SHA-256 校验值，已拒绝下载" : "Update manifest is missing a valid SHA-256 digest."
        case .checksumMismatch:
            return zh ? "安装包 SHA-256 完整性校验失败，已自动删除损坏文件" : "Package SHA-256 verification failed; corrupted file removed."
        case .downloadTooLarge:
            return zh ? "更新包体积超出安全上限，已中止下载" : "Update package exceeded safety size limit."
        case .downloadSizeMismatch:
            return zh ? "安装包文件大小与清单声明不符，已自动删除异常文件" : "Downloaded package size mismatch; file removed."
        case .httpStatus(let code):
            return zh ? "更新服务器返回异常状态 (HTTP \(code))" : "Update server returned HTTP \(code)."
        case .networkOffline:
            return zh ? "网络连接不可用，请检查网络后重试" : "No internet connection. Please check your network and retry."
        case .networkTimeout:
            switch context {
            case .download:
                return zh ? "下载更新超时，请稍后重试" : "Update download timed out. Please retry."
            case .check, .install:
                return zh ? "检查更新超时，请稍后重试" : "Update check timed out. Please retry."
            }
        case .networkFailure:
            return zh ? "网络请求失败，请稍后重试" : "Network request failed. Please try again."
        case .cancelled:
            return zh ? "已取消更新" : "Update cancelled."
        case .unsupportedPackageFormat:
            return zh ? "不支持的安装包格式，请前往下载页手动更新" : "Unsupported installer package format; please use the download page."
        case .invalidAppBundle:
            return zh ? "安装包内容或签名校验未通过，已中止安装" : "Staged app bundle or code signature verification failed."
        case .installLocationNotWritable:
            return zh ? "当前应用所在目录不可写，请手动覆盖安装" : "Current app location is not writable; please install manually."
        case .installFailed:
            return zh ? "准备安装更新时出错，可前往下载页手动更新" : "Failed to prepare update installation. You can update manually from the download page."
        }
    }
}
