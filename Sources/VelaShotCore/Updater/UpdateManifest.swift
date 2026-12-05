import Foundation

public enum UpdateConstants {
    public static let defaultFeedURLString = "https://velacloud.app/updates/velashot/latest.json"
    public static let feedURLEnvironmentKey = "VELASHOT_UPDATE_URL"
    public static let expectedProduct = "velashot"
    public static let expectedBundleIdentifier = "app.velacloud.velashot"
    public static let defaultBundleName = "VelaShot.app"
    public static let minimumOSVersion = "15.0"
    public static let trustedDownloadHost = "velacloud.app"
    public static let trustedDownloadHosts: Set<String> = [
        "velacloud.app",
        "download.velacloud.app",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]
    public static let supportedSchemaVersion = 1
    public static let defaultDownloadPageURLString = "https://github.com/velacloud-app/VelaShot/releases"
    public static let defaultCheckIntervalHours: Int = 24
    public static let maxManifestBytes: Int = 512 * 1024 // 512 KiB streaming manifest safety cap
    public static let maxRedirectHops: Int = 5
    public static let maxDownloadBytes: Int64 = 256 * 1024 * 1024 // 256 MB hard safety cap
}

public enum UpdateArchitecture: String, Codable, Equatable, Sendable {
    case arm64
    case x64

    public static var current: UpdateArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        return .x64
        #endif
    }

    public var preferredPlatformKeys: [String] {
        switch self {
        case .arm64:
            return ["macos-arm64", "macos-universal"]
        case .x64:
            return ["macos-x64", "macos-x86_64", "macos-universal"]
        }
    }
}

public enum UpdateArtifactStatus: Equatable, Sendable {
    case available
    case comingSoon
    case unknown(String)

    public var rawValue: String {
        switch self {
        case .available: return "available"
        case .comingSoon: return "coming_soon"
        case .unknown(let value): return value
        }
    }

    public init(rawValue: String) {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "available":
            self = .available
        case "coming_soon", "coming-soon", "pending":
            self = .comingSoon
        default:
            self = .unknown(normalized)
        }
    }
}

extension UpdateArtifactStatus: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.init(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum UpdatePackageFormat: String, Codable, Equatable, Sendable {
    case dmg
    case zip
    case unknown

    public static func detect(explicitFormat: String?, url: URL) -> UpdatePackageFormat {
        if let raw = explicitFormat?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            if raw == "dmg" || raw.hasSuffix(".dmg") { return .dmg }
            if raw == "zip" || raw.hasSuffix(".zip") { return .zip }
        }
        switch url.pathExtension.lowercased() {
        case "dmg": return .dmg
        case "zip": return .zip
        default: return .unknown
        }
    }
}

public struct LocalizedReleaseNotes: Codable, Equatable, Sendable {
    public var zh: String?
    public var en: String?

    public init(zh: String? = nil, en: String? = nil) {
        self.zh = zh
        self.en = en
    }

    private enum CodingKeys: String, CodingKey {
        case zh
        case en
        case zhHans = "zh-Hans"
        case zhCN = "zh_CN"
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let plain = try? single.decode(String.self)
        {
            self.zh = plain
            self.en = plain
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let zhPrimary = try container.decodeIfPresent(String.self, forKey: .zh)
        let zhHans = try container.decodeIfPresent(String.self, forKey: .zhHans)
        let zhCN = try container.decodeIfPresent(String.self, forKey: .zhCN)
        self.zh = zhPrimary ?? zhHans ?? zhCN
        self.en = try container.decodeIfPresent(String.self, forKey: .en)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(zh, forKey: .zh)
        try container.encodeIfPresent(en, forKey: .en)
    }

    public func localizedText(for language: String) -> String {
        let prefersChinese = language.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix("zh")

        let primary = prefersChinese ? zh : en
        let fallback = prefersChinese ? en : zh

        if let p = primary?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            return p
        }
        if let f = fallback?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty {
            return f
        }
        return ""
    }
}

public struct UpdatePlatformArtifact: Codable, Equatable, Sendable {
    public var status: UpdateArtifactStatus
    public var url: String?
    public var sha256: String?
    public var sizeBytes: Int64?
    public var format: String?
    public var filename: String?
    public var minOSVersion: String?
    public var notes: String?

    public init(
        status: UpdateArtifactStatus = .available,
        url: String? = nil,
        sha256: String? = nil,
        sizeBytes: Int64? = nil,
        format: String? = nil,
        filename: String? = nil,
        minOSVersion: String? = nil,
        notes: String? = nil
    ) {
        self.status = status
        self.url = url
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.format = format
        self.filename = filename
        self.minOSVersion = minOSVersion
        self.notes = notes
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case url
        case downloadURL = "download_url"
        case sha256
        case sizeBytes = "size_bytes"
        case size
        case format
        case packageType = "package_type"
        case filename
        case fileName = "file_name"
        case minOS = "min_os"
        case minOSVersion = "min_os_version"
        case minMacOSVersion = "min_macos_version"
        case notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedURL = try container.decodeIfPresent(String.self, forKey: .url)
            ?? container.decodeIfPresent(String.self, forKey: .downloadURL)
        if let decodedStatus = try container.decodeIfPresent(UpdateArtifactStatus.self, forKey: .status) {
            self.status = decodedStatus
        } else {
            self.status = (decodedURL?.isEmpty == false) ? .available : .comingSoon
        }
        self.url = decodedURL
        self.sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        self.sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes)
            ?? container.decodeIfPresent(Int64.self, forKey: .size)
        self.format = try container.decodeIfPresent(String.self, forKey: .format)
            ?? container.decodeIfPresent(String.self, forKey: .packageType)
        self.filename = try container.decodeIfPresent(String.self, forKey: .filename)
            ?? container.decodeIfPresent(String.self, forKey: .fileName)
        self.minOSVersion = try container.decodeIfPresent(String.self, forKey: .minOS)
            ?? container.decodeIfPresent(String.self, forKey: .minOSVersion)
            ?? container.decodeIfPresent(String.self, forKey: .minMacOSVersion)
        self.notes = try container.decodeIfPresent(String.self, forKey: .notes)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(url, forKey: .url)
        try container.encodeIfPresent(sha256, forKey: .sha256)
        try container.encodeIfPresent(sizeBytes, forKey: .sizeBytes)
        try container.encodeIfPresent(format, forKey: .format)
        try container.encodeIfPresent(filename, forKey: .filename)
        try container.encodeIfPresent(minOSVersion, forKey: .minOS)
        try container.encodeIfPresent(notes, forKey: .notes)
    }
}

public struct UpdateManifest: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var product: String
    public var displayName: String
    public var channel: String
    public var version: String
    public var build: Int?
    public var publishedAt: String?
    public var releaseNotes: LocalizedReleaseNotes?
    public var homepageURL: String?
    public var downloadPageURL: String?
    public var mandatory: Bool
    public var minOSVersion: String?
    public var platforms: [String: UpdatePlatformArtifact]

    public init(
        schemaVersion: Int = UpdateConstants.supportedSchemaVersion,
        product: String = UpdateConstants.expectedProduct,
        displayName: String = "VelaShot",
        channel: String = "stable",
        version: String,
        build: Int? = nil,
        publishedAt: String? = nil,
        releaseNotes: LocalizedReleaseNotes? = nil,
        homepageURL: String? = nil,
        downloadPageURL: String? = nil,
        mandatory: Bool = false,
        minOSVersion: String? = nil,
        platforms: [String: UpdatePlatformArtifact] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.product = product
        self.displayName = displayName
        self.channel = channel
        self.version = version
        self.build = build
        self.publishedAt = publishedAt
        self.releaseNotes = releaseNotes
        self.homepageURL = homepageURL
        self.downloadPageURL = downloadPageURL
        self.mandatory = mandatory
        self.minOSVersion = minOSVersion
        self.platforms = platforms
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case product
        case displayName = "display_name"
        case channel
        case version
        case build
        case publishedAt = "published_at"
        case releaseNotes = "release_notes"
        case homepageURL = "homepage_url"
        case downloadPageURL = "download_page_url"
        case mandatory
        case minOS = "min_os"
        case minOSVersion = "min_os_version"
        case minMacOSVersion = "min_macos_version"
        case platforms
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.product = try container.decode(String.self, forKey: .product)
        self.displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? self.product
        self.channel = try container.decodeIfPresent(String.self, forKey: .channel) ?? "stable"
        self.version = try container.decode(String.self, forKey: .version)

        if let intBuild = try? container.decodeIfPresent(Int.self, forKey: .build) {
            self.build = intBuild
        } else if let strBuild = try? container.decodeIfPresent(String.self, forKey: .build),
                  let parsedBuild = Int(strBuild.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            self.build = parsedBuild
        } else {
            self.build = nil
        }

        self.publishedAt = try container.decodeIfPresent(String.self, forKey: .publishedAt)
        self.releaseNotes = try container.decodeIfPresent(LocalizedReleaseNotes.self, forKey: .releaseNotes)
        self.homepageURL = try container.decodeIfPresent(String.self, forKey: .homepageURL)
        self.downloadPageURL = try container.decodeIfPresent(String.self, forKey: .downloadPageURL)
        self.mandatory = try container.decodeIfPresent(Bool.self, forKey: .mandatory) ?? false
        self.minOSVersion = try container.decodeIfPresent(String.self, forKey: .minOS)
            ?? container.decodeIfPresent(String.self, forKey: .minOSVersion)
            ?? container.decodeIfPresent(String.self, forKey: .minMacOSVersion)
        self.platforms = try container.decodeIfPresent([String: UpdatePlatformArtifact].self, forKey: .platforms) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(product, forKey: .product)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(channel, forKey: .channel)
        try container.encode(version, forKey: .version)
        try container.encodeIfPresent(build, forKey: .build)
        try container.encodeIfPresent(publishedAt, forKey: .publishedAt)
        try container.encodeIfPresent(releaseNotes, forKey: .releaseNotes)
        try container.encodeIfPresent(homepageURL, forKey: .homepageURL)
        try container.encodeIfPresent(downloadPageURL, forKey: .downloadPageURL)
        try container.encode(mandatory, forKey: .mandatory)
        try container.encodeIfPresent(minOSVersion, forKey: .minOS)
        try container.encode(platforms, forKey: .platforms)
    }

    public var publishedDate: Date? {
        guard let raw = publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractional.date(from: raw) {
            return parsed
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    /// Selects the most appropriate macOS platform artifact for the requested CPU architecture.
    /// First prefers an `.available` entry in priority order, then falls back to any matching entry
    /// (e.g. `.comingSoon`) so the UI can distinguish coming-soon vs available cleanly.
    public func selectPlatform(for arch: UpdateArchitecture = .current) -> (key: String, artifact: UpdatePlatformArtifact)? {
        let keys = arch.preferredPlatformKeys
        for key in keys {
            if let artifact = platforms[key], artifact.status == .available {
                return (key, artifact)
            }
        }
        for key in keys {
            if let artifact = platforms[key] {
                return (key, artifact)
            }
        }
        return nil
    }

    /// Returns a validated HTTPS (or loopback HTTP in test setups) download/homepage URL suitable for opening in a browser.
    public var validatedDownloadPageURL: URL? {
        for candidate in [downloadPageURL, homepageURL] {
            guard let raw = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  let url = URL(string: raw),
                  UpdateSecurityValidator.isAllowedWebPageURL(url)
            else {
                continue
            }
            return url
        }
        return URL(string: UpdateConstants.defaultDownloadPageURLString)
    }

    public func localizedReleaseNotes(for language: String) -> String {
        releaseNotes?.localizedText(for: language) ?? ""
    }
}

// MARK: - Fail-Closed Security Validators

public enum UpdateSecurityValidator {
    /// Normalizes a URL host (lowercased, stripping IPv6 brackets if present).
    public static func normalizedHost(of url: URL) -> String? {
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }
        if rawHost.hasPrefix("[") && rawHost.hasSuffix("]") && rawHost.count > 2 {
            return String(rawHost.dropFirst().dropLast())
        }
        return rawHost
    }

    /// Returns `true` strictly for exact loopback hosts (`127.0.0.1`, `localhost`, `::1`).
    public static func isLoopbackHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unbracketed: String
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") && normalized.count > 2 {
            unbracketed = String(normalized.dropFirst().dropLast())
        } else {
            unbracketed = normalized
        }
        return unbracketed == "127.0.0.1" || unbracketed == "localhost" || unbracketed == "::1"
    }

    /// Returns `true` strictly for exact hosts listed in `UpdateConstants.trustedDownloadHosts`.
    public static func isTrustedDownloadHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return UpdateConstants.trustedDownloadHosts.contains(normalized)
    }

    /// Validates an update feed or download URL:
    /// - Rejects embedded user/password credentials
    /// - Requires `https://`, allowing `http://` strictly for loopback hosts (`127.0.0.1`, `localhost`, `::1`)
    public static func isAllowedUpdateURL(_ url: URL) -> Bool {
        guard url.user == nil, url.password == nil else { return false }
        guard let scheme = url.scheme?.lowercased(),
              let host = normalizedHost(of: url)
        else {
            return false
        }

        switch scheme {
        case "https":
            return true
        case "http":
            return isLoopbackHost(host)
        default:
            return false
        }
    }

    /// Validates a download artifact URL relative to the manifest feed URL:
    /// - Both URLs must satisfy `isAllowedUpdateURL`
    /// - Prohibits HTTPS -> HTTP protocol downgrade
    /// - Requires download host to match feed host OR an exact trusted HTTPS host/CDN
    ///   (`velacloud.app`, `download.velacloud.app`, `github.com`,
    ///    `objects.githubusercontent.com`, `release-assets.githubusercontent.com`)
    public static func isAllowedDownloadURL(_ downloadURL: URL, feedURL: URL) -> Bool {
        guard isAllowedUpdateURL(feedURL), isAllowedUpdateURL(downloadURL) else {
            return false
        }
        guard let feedScheme = feedURL.scheme?.lowercased(),
              let downloadScheme = downloadURL.scheme?.lowercased(),
              let feedHost = normalizedHost(of: feedURL),
              let downloadHost = normalizedHost(of: downloadURL)
        else {
            return false
        }

        // Never downgrade from HTTPS feed to HTTP download (not even to loopback).
        if feedScheme == "https" && downloadScheme != "https" {
            return false
        }

        if downloadHost == feedHost {
            return true
        }
        if downloadScheme == "https" && isTrustedDownloadHost(downloadHost) {
            return true
        }
        return false
    }

    /// Validates browser-openable homepage / download page URLs.
    public static func isAllowedWebPageURL(_ url: URL) -> Bool {
        isAllowedUpdateURL(url)
    }

    /// Validates and normalizes a 64-hex-character SHA-256 digest string.
    public static func normalizedSHA256Hex(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.count == 64
        else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let isHex = (v >= 48 && v <= 57) // 0-9
                || (v >= 65 && v <= 70) // A-F
                || (v >= 97 && v <= 102) // a-f
            if !isHex { return nil }
        }
        return trimmed.lowercased()
    }

    /// Constant-time comparison of two normalized 64-hex SHA-256 digests.
    public static func verifySHA256Match(expected: String, actual: String) -> Bool {
        guard let normExpected = normalizedSHA256Hex(expected),
              let normActual = normalizedSHA256Hex(actual)
        else {
            return false
        }
        let expectedBytes = Array(normExpected.utf8)
        let actualBytes = Array(normActual.utf8)
        guard expectedBytes.count == actualBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<expectedBytes.count {
            diff |= expectedBytes[i] ^ actualBytes[i]
        }
        return diff == 0
    }

    /// Resolves and validates the manifest feed URL (`VELASHOT_UPDATE_URL` override or default official feed).
    public static func resolveFeedURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        let raw = environment[UpdateConstants.feedURLEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = (raw?.isEmpty == false) ? raw! : UpdateConstants.defaultFeedURLString
        guard let url = URL(string: candidate) else {
            throw UpdateError.invalidFeedURL(candidate)
        }
        guard isAllowedUpdateURL(url) else {
            throw UpdateError.insecureURL(candidate)
        }
        return url
    }
}

// MARK: - Errors & Decision Models

public enum UpdateError: Error, Equatable, Sendable {
    case invalidFeedURL(String)
    case insecureURL(String)
    case untrustedDownloadHost(host: String, expectedHost: String)
    case tooManyRedirects(Int)
    case unsupportedSchemaVersion(Int)
    case productMismatch(expected: String, actual: String)
    case invalidVersion(String)
    case missingDownloadURL
    case invalidChecksumFormat
    case checksumMismatch(expected: String, actual: String)
    case manifestTooLarge(Int64)
    case downloadTooLarge(Int64)
    case downloadSizeMismatch(expected: Int64, actual: Int64)
    case malformedManifest(String)
    case httpStatus(Int)
    case networkOffline
    case networkTimeout
    case networkFailure(String)
    case cancelled
    case unsupportedPackageFormat(String)
    case invalidAppBundle(String)
    case installLocationNotWritable(String)
    case installFailed(String)
}

public struct UpdateReleaseInfo: Equatable, Sendable {
    public let manifest: UpdateManifest
    public let platformKey: String
    public let artifact: UpdatePlatformArtifact
    public let version: SemanticVersion
    public let build: Int?
    public let downloadURL: URL
    public let sha256: String
    public let sizeBytes: Int64?
    public let packageFormat: UpdatePackageFormat
    public let suggestedFilename: String
    public let downloadPageURL: URL?
    public let mandatory: Bool

    public init(
        manifest: UpdateManifest,
        platformKey: String,
        artifact: UpdatePlatformArtifact,
        version: SemanticVersion,
        build: Int?,
        downloadURL: URL,
        sha256: String,
        sizeBytes: Int64?,
        packageFormat: UpdatePackageFormat,
        suggestedFilename: String,
        downloadPageURL: URL?,
        mandatory: Bool
    ) {
        self.manifest = manifest
        self.platformKey = platformKey
        self.artifact = artifact
        self.version = version
        self.build = build
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.packageFormat = packageFormat
        self.suggestedFilename = suggestedFilename
        self.downloadPageURL = downloadPageURL
        self.mandatory = mandatory
    }

    public var sha256ShortPrefix: String {
        String(sha256.prefix(12))
    }

    public var skippedToken: String {
        SemanticVersion.skippedToken(version: version, build: build)
    }

    public func localizedReleaseNotes(for language: String) -> String {
        manifest.localizedReleaseNotes(for: language)
    }
}

public struct UpdateComingSoonInfo: Equatable, Sendable {
    public let manifest: UpdateManifest
    public let version: SemanticVersion
    public let platformKey: String?
    public let downloadPageURL: URL?

    public init(
        manifest: UpdateManifest,
        version: SemanticVersion,
        platformKey: String?,
        downloadPageURL: URL?
    ) {
        self.manifest = manifest
        self.version = version
        self.platformKey = platformKey
        self.downloadPageURL = downloadPageURL
    }

    public func localizedReleaseNotes(for language: String) -> String {
        manifest.localizedReleaseNotes(for: language)
    }
}

public enum UpdateCheckDecision: Equatable, Sendable {
    case upToDate
    case updateAvailable(UpdateReleaseInfo)
    case comingSoon(UpdateComingSoonInfo)
    case skipped(UpdateReleaseInfo)
    case incompatibleOS(requiredOSVersion: SemanticVersion, release: UpdateReleaseInfo)
}

// MARK: - Manifest Evaluator

public enum UpdateEvaluator {
    public static func evaluate(
        manifest: UpdateManifest,
        feedURL: URL,
        currentVersion: SemanticVersion,
        currentBuild: Int?,
        currentOSVersion: SemanticVersion = .currentMacOSVersion,
        architecture: UpdateArchitecture = .current,
        skippedVersion: String? = nil,
        respectSkippedVersion: Bool = true,
        expectedProduct: String = UpdateConstants.expectedProduct
    ) throws -> UpdateCheckDecision {
        guard manifest.schemaVersion == UpdateConstants.supportedSchemaVersion else {
            throw UpdateError.unsupportedSchemaVersion(manifest.schemaVersion)
        }
        guard manifest.product.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                == expectedProduct.lowercased()
        else {
            throw UpdateError.productMismatch(expected: expectedProduct, actual: manifest.product)
        }
        guard let remoteVersion = SemanticVersion(string: manifest.version) else {
            throw UpdateError.invalidVersion(manifest.version)
        }

        let isNewer = SemanticVersion.isNewer(
            remoteVersion: remoteVersion,
            remoteBuild: manifest.build,
            thanCurrentVersion: currentVersion,
            currentBuild: currentBuild
        )

        let selected = manifest.selectPlatform(for: architecture)

        // Check version <= before coming_soon so current or older releases always return .upToDate.
        guard let (platformKey, artifact) = selected else {
            guard isNewer else {
                return .upToDate
            }
            return .comingSoon(
                UpdateComingSoonInfo(
                    manifest: manifest,
                    version: remoteVersion,
                    platformKey: nil,
                    downloadPageURL: manifest.validatedDownloadPageURL
                )
            )
        }

        guard artifact.status == .available else {
            guard isNewer else {
                return .upToDate
            }
            return .comingSoon(
                UpdateComingSoonInfo(
                    manifest: manifest,
                    version: remoteVersion,
                    platformKey: platformKey,
                    downloadPageURL: manifest.validatedDownloadPageURL
                )
            )
        }

        // Fail-closed validation for `"available"` artifacts: require valid secure URL, trusted host, and 64-hex SHA-256.
        guard let rawURL = artifact.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty,
              let downloadURL = URL(string: rawURL)
        else {
            throw UpdateError.missingDownloadURL
        }

        guard UpdateSecurityValidator.isAllowedUpdateURL(downloadURL) else {
            throw UpdateError.insecureURL(rawURL)
        }

        guard UpdateSecurityValidator.isAllowedDownloadURL(downloadURL, feedURL: feedURL) else {
            let host = UpdateSecurityValidator.normalizedHost(of: downloadURL) ?? rawURL
            let expectedHost = UpdateSecurityValidator.normalizedHost(of: feedURL) ?? UpdateConstants.trustedDownloadHost
            throw UpdateError.untrustedDownloadHost(host: host, expectedHost: expectedHost)
        }

        guard let normalizedSHA = UpdateSecurityValidator.normalizedSHA256Hex(artifact.sha256) else {
            throw UpdateError.invalidChecksumFormat
        }

        guard isNewer else {
            return .upToDate
        }

        let format = UpdatePackageFormat.detect(explicitFormat: artifact.format, url: downloadURL)
        let suggestedFilename = Self.sanitizedFilename(
            explicit: artifact.filename,
            url: downloadURL,
            version: remoteVersion,
            format: format
        )

        let release = UpdateReleaseInfo(
            manifest: manifest,
            platformKey: platformKey,
            artifact: artifact,
            version: remoteVersion,
            build: manifest.build,
            downloadURL: downloadURL,
            sha256: normalizedSHA,
            sizeBytes: artifact.sizeBytes,
            packageFormat: format,
            suggestedFilename: suggestedFilename,
            downloadPageURL: manifest.validatedDownloadPageURL,
            mandatory: manifest.mandatory
        )

        // Check minimum macOS requirement (artifact overrides manifest; defaults to VelaShot's 15.0 baseline).
        let rawMinOS = [artifact.minOSVersion, manifest.minOSVersion, UpdateConstants.minimumOSVersion]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        if let rawMinOS,
           let requiredOS = SemanticVersion(osVersionString: rawMinOS),
           currentOSVersion < requiredOS
        {
            return .incompatibleOS(requiredOSVersion: requiredOS, release: release)
        }

        // Respect skipped version for background non-mandatory updates using exact SemVer + build awareness
        // so hotfix builds sharing the same SemVer are never silently suppressed.
        if respectSkippedVersion && !manifest.mandatory,
           let skippedRaw = skippedVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !skippedRaw.isEmpty,
           let parsedSkipped = SemanticVersion.parseSkippedToken(skippedRaw),
           parsedSkipped.version == remoteVersion,
           parsedSkipped.build == manifest.build
        {
            return .skipped(release)
        }

        return .updateAvailable(release)
    }

    private static func sanitizedFilename(
        explicit: String?,
        url: URL,
        version: SemanticVersion,
        format: UpdatePackageFormat
    ) -> String {
        let candidate = explicit?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName: String
        if let candidate, !candidate.isEmpty {
            rawName = (candidate as NSString).lastPathComponent
        } else {
            rawName = url.lastPathComponent
        }
        let cleaned = rawName.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        if !cleaned.isEmpty && cleaned != "." && cleaned != ".." {
            return cleaned
        }
        let ext = format == .zip ? "zip" : "dmg"
        return "VelaShot_\(version).\(ext)"
    }
}

// MARK: - App Bundle & Install Target Validator (Pure Foundation)

public enum UpdateBundleValidator {
    public enum InstallTargetStatus: Equatable, Sendable {
        case writableAppBundle(URL)
        case notAppBundle(URL)
        case translocated(URL)
        case readOnlyLocation(URL)
    }

    public struct ValidatedAppBundle: Equatable, Sendable {
        public let appURL: URL
        public let bundleIdentifier: String
        public let shortVersion: String?
        public let executableURL: URL

        public init(appURL: URL, bundleIdentifier: String, shortVersion: String?, executableURL: URL) {
            self.appURL = appURL
            self.bundleIdentifier = bundleIdentifier
            self.shortVersion = shortVersion
            self.executableURL = executableURL
        }
    }

    /// Inspects whether the currently running bundle can be safely atomically replaced in place.
    public static func inspectInstallTarget(
        bundleURL: URL,
        fileManager: FileManager = .default
    ) -> InstallTargetStatus {
        let standardized = bundleURL.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathExtension.lowercased() == "app" else {
            return .notAppBundle(resolved)
        }
        if standardized.path.contains("/AppTranslocation/") || resolved.path.contains("/AppTranslocation/") {
            return .translocated(resolved)
        }
        if let values = try? resolved.resourceValues(forKeys: [.volumeIsReadOnlyKey]),
           values.volumeIsReadOnly == true
        {
            return .readOnlyLocation(resolved)
        }
        let parentDir = resolved.deletingLastPathComponent()
        guard fileManager.isWritableFile(atPath: parentDir.path),
              fileManager.isWritableFile(atPath: resolved.path)
        else {
            return .readOnlyLocation(resolved)
        }
        return .writableAppBundle(resolved)
    }

    /// Validates an extracted `.app` bundle's `Info.plist` (`CFBundleIdentifier`) and executable before swap.
    public static func validateExtractedAppBundle(
        at appURL: URL,
        expectedBundleID: String = UpdateConstants.expectedBundleIdentifier,
        fileManager: FileManager = .default
    ) throws -> ValidatedAppBundle {
        guard !Self.isSymbolicLink(at: appURL, fileManager: fileManager) else {
            throw UpdateError.invalidAppBundle("App bundle must not be a symbolic link")
        }
        var appIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: appURL.path, isDirectory: &appIsDir), appIsDir.boolValue else {
            throw UpdateError.invalidAppBundle("Missing .app bundle directory")
        }

        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        guard !Self.isSymbolicLink(at: contentsURL, fileManager: fileManager) else {
            throw UpdateError.invalidAppBundle("Contents must not be a symbolic link")
        }

        let infoPlistURL = contentsURL.appendingPathComponent("Info.plist", isDirectory: false)
        guard !Self.isSymbolicLink(at: infoPlistURL, fileManager: fileManager) else {
            throw UpdateError.invalidAppBundle("Contents/Info.plist must not be a symbolic link")
        }
        guard fileManager.fileExists(atPath: infoPlistURL.path),
              let data = try? Data(contentsOf: infoPlistURL),
              let rawPlist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = rawPlist as? [String: Any]
        else {
            throw UpdateError.invalidAppBundle("Missing or unreadable Contents/Info.plist")
        }

        guard let bundleID = dict["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleID
        else {
            let actual = (dict["CFBundleIdentifier"] as? String) ?? "<missing>"
            throw UpdateError.invalidAppBundle("Bundle identifier mismatch: expected \(expectedBundleID), got \(actual)")
        }

        guard let executableName = dict["CFBundleExecutable"] as? String,
              !executableName.isEmpty,
              executableName.trimmingCharacters(in: .whitespacesAndNewlines) == executableName,
              !executableName.contains("/"),
              !executableName.contains("\\"),
              !executableName.contains(".."),
              !executableName.contains("\0"),
              executableName != "."
        else {
            throw UpdateError.invalidAppBundle("Missing or invalid CFBundleExecutable")
        }

        let macOSDir = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        guard !Self.isSymbolicLink(at: macOSDir, fileManager: fileManager) else {
            throw UpdateError.invalidAppBundle("Contents/MacOS must not be a symbolic link")
        }
        var macOSIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: macOSDir.path, isDirectory: &macOSIsDir), macOSIsDir.boolValue else {
            throw UpdateError.invalidAppBundle("Missing Contents/MacOS directory")
        }

        let executableURL = macOSDir.appendingPathComponent(executableName, isDirectory: false)
        var execIsDir: ObjCBool = false
        guard fileManager.fileExists(atPath: executableURL.path, isDirectory: &execIsDir), !execIsDir.boolValue else {
            throw UpdateError.invalidAppBundle("Missing executable at Contents/MacOS/\(executableName)")
        }

        // Defend against symlinks or path traversal escaping Contents/MacOS/.
        let resolvedMacOSDir = macOSDir.resolvingSymlinksInPath().standardizedFileURL
        let resolvedExecutable = executableURL.resolvingSymlinksInPath().standardizedFileURL
        let expectedPrefix = resolvedMacOSDir.path.hasSuffix("/") ? resolvedMacOSDir.path : resolvedMacOSDir.path + "/"
        guard resolvedExecutable.path.hasPrefix(expectedPrefix) else {
            throw UpdateError.invalidAppBundle("Executable escapes Contents/MacOS directory")
        }

        // Verify the binary starts with a valid Mach-O / Universal Fat Mach-O header.
        guard Self.hasValidMachOHeader(at: resolvedExecutable) else {
            throw UpdateError.invalidAppBundle("Executable at Contents/MacOS/\(executableName) is not a valid Mach-O binary")
        }

        let shortVersion = dict["CFBundleShortVersionString"] as? String
        return ValidatedAppBundle(
            appURL: appURL,
            bundleIdentifier: bundleID,
            shortVersion: shortVersion,
            executableURL: resolvedExecutable
        )
    }

    /// Checks whether the file at `fileURL` begins with a valid Mach-O (32/64-bit) or Universal Fat Mach-O magic header.
    public static func hasValidMachOHeader(at fileURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count >= 4 else { return false }

        let b0 = UInt32(header[0])
        let b1 = UInt32(header[1])
        let b2 = UInt32(header[2])
        let b3 = UInt32(header[3])
        let magic = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3

        switch magic {
        case 0xFEEDFACE, // MH_MAGIC (32-bit BE)
             0xCEFAEDFE, // MH_CIGAM (32-bit LE)
             0xFEEDFACF, // MH_MAGIC_64 (64-bit BE)
             0xCFFAEDFE: // MH_CIGAM_64 (64-bit LE)
            return true
        case 0xCAFEBABE, // FAT_MAGIC (BE)
             0xCAFEBABF: // FAT_MAGIC_64 (BE)
            guard header.count >= 8 else { return false }
            let nfatArch = (UInt32(header[4]) << 24) | (UInt32(header[5]) << 16) | (UInt32(header[6]) << 8) | UInt32(header[7])
            return (1...32).contains(nfatArch)
        case 0xBEBAFECA, // FAT_CIGAM (LE)
             0xBFBAFECA: // FAT_CIGAM_64 (LE)
            guard header.count >= 8 else { return false }
            let nfatArch = UInt32(header[4]) | (UInt32(header[5]) << 8) | (UInt32(header[6]) << 16) | (UInt32(header[7]) << 24)
            return (1...32).contains(nfatArch)
        default:
            return false
        }
    }

    /// Locates an `.app` bundle inside an extracted ZIP directory or mounted DMG volume (up to depth 2).
    /// Rejects symbolic links and any resolved path escaping `directory`.
    public static func findAppBundle(
        in directory: URL,
        preferredName: String = UpdateConstants.defaultBundleName,
        fileManager: FileManager = .default
    ) -> URL? {
        func isSafeCandidateApp(_ candidate: URL) -> Bool {
            guard !Self.isSymbolicLink(at: candidate, fileManager: fileManager) else {
                return false
            }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
                return false
            }
            guard Self.isStrictlyInside(candidate, directory: directory) else {
                return false
            }
            let contents = candidate.appendingPathComponent("Contents", isDirectory: true)
            let infoPlist = contents.appendingPathComponent("Info.plist", isDirectory: false)
            let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
            guard !Self.isSymbolicLink(at: contents, fileManager: fileManager),
                  !Self.isSymbolicLink(at: infoPlist, fileManager: fileManager),
                  !Self.isSymbolicLink(at: macOS, fileManager: fileManager)
            else {
                return false
            }
            return true
        }

        let preferred = directory.appendingPathComponent(preferredName, isDirectory: true)
        if isSafeCandidateApp(preferred) {
            return preferred
        }

        guard let topItems = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        if let directApp = topItems.first(where: {
            $0.pathExtension.lowercased() == "app" && isSafeCandidateApp($0)
        }) {
            return directApp
        }

        // Depth 2 search (e.g. ZIP wrapping a top-level folder containing VelaShot.app)
        for item in topItems {
            guard !Self.isSymbolicLink(at: item, fileManager: fileManager),
                  Self.isStrictlyInside(item, directory: directory),
                  let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink != true,
                  values.isDirectory == true
            else {
                continue
            }
            let nestedPreferred = item.appendingPathComponent(preferredName, isDirectory: true)
            if isSafeCandidateApp(nestedPreferred) {
                return nestedPreferred
            }
            if let nestedItems = try? fileManager.contentsOfDirectory(
                at: item,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ), let nestedApp = nestedItems.first(where: {
                $0.pathExtension.lowercased() == "app" && isSafeCandidateApp($0)
            }) {
                return nestedApp
            }
        }
        return nil
    }

    private static func isSymbolicLink(at url: URL, fileManager: FileManager) -> Bool {
        var cleanPath = url.standardizedFileURL.path
        while cleanPath.count > 1 && cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        if let attrs = try? fileManager.attributesOfItem(atPath: cleanPath),
           let fileType = attrs[.type] as? FileAttributeType,
           fileType == .typeSymbolicLink
        {
            return true
        }
        let checkURL = URL(fileURLWithPath: cleanPath, isDirectory: false)
        if let values = try? checkURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           values.isSymbolicLink == true
        {
            return true
        }
        return false
    }

    private static func isStrictlyInside(_ candidate: URL, directory: URL) -> Bool {
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        let dirPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : resolvedDir + "/"
        return resolvedCandidate.hasPrefix(dirPrefix) && resolvedCandidate.count > dirPrefix.count
    }
}
