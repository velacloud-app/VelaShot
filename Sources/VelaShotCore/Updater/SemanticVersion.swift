import Foundation

/// SemVer 2.0.0 version value (`MAJOR.MINOR.PATCH` with optional prerelease identifiers)
/// plus helper routines for macOS OS version strings and optional build number comparison.
public struct SemanticVersion: Equatable, Hashable, Comparable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
    }

    /// Parses a strict `MAJOR.MINOR.PATCH` string (with optional leading `v`/`V`,
    /// optional `-prerelease`, and optional `+buildmeta` which is ignored for precedence).
    public init?(string raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let strippedPrefix: Substring
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            strippedPrefix = trimmed.dropFirst()
        } else {
            strippedPrefix = trimmed[...]
        }
        guard !strippedPrefix.isEmpty else { return nil }

        // Strip optional +build metadata (must be non-empty if '+' is present)
        let withoutBuild: Substring
        if let plusIndex = strippedPrefix.firstIndex(of: "+") {
            let buildPart = strippedPrefix[strippedPrefix.index(after: plusIndex)...]
            guard !buildPart.isEmpty else { return nil }
            withoutBuild = strippedPrefix[..<plusIndex]
        } else {
            withoutBuild = strippedPrefix
        }

        // Split optional -prerelease
        let corePart: Substring
        let prereleaseParts: [String]
        if let hyphenIndex = withoutBuild.firstIndex(of: "-") {
            corePart = withoutBuild[..<hyphenIndex]
            let prePart = withoutBuild[withoutBuild.index(after: hyphenIndex)...]
            guard !prePart.isEmpty else { return nil }
            let identifiers = prePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !identifiers.isEmpty, identifiers.allSatisfy({ Self.isValidPrereleaseIdentifier($0) }) else {
                return nil
            }
            prereleaseParts = identifiers
        } else {
            corePart = withoutBuild
            prereleaseParts = []
        }

        let components = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 3,
              let maj = Self.parseStrictDecimal(components[0]),
              let min = Self.parseStrictDecimal(components[1]),
              let pat = Self.parseStrictDecimal(components[2])
        else {
            return nil
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        self.prerelease = prereleaseParts
    }

    /// Parses macOS-style OS version strings such as `"15"`, `"15.0"`, or `"15.4.1"`.
    public init?(osVersionString raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let cleaned = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed
        let components = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(components.count) else { return nil }

        guard let maj = Self.parseStrictDecimal(components[0]) else { return nil }
        let min: Int
        if components.count >= 2 {
            guard let parsed = Self.parseStrictDecimal(components[1]) else { return nil }
            min = parsed
        } else {
            min = 0
        }
        let pat: Int
        if components.count == 3 {
            guard let parsed = Self.parseStrictDecimal(components[2]) else { return nil }
            pat = parsed
        } else {
            pat = 0
        }

        self.major = maj
        self.minor = min
        self.patch = pat
        self.prerelease = []
    }

    public static var currentMacOSVersion: SemanticVersion {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return SemanticVersion(
            major: v.majorVersion,
            minor: v.minorVersion,
            patch: v.patchVersion
        )
    }

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        if prerelease.isEmpty {
            return base
        }
        return "\(base)-\(prerelease.joined(separator: "."))"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Per SemVer 2.0.0: a prerelease version has lower precedence than a normal version.
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<count {
            let left = lhs.prerelease[index]
            let right = rhs.prerelease[index]
            if left == right { continue }

            let leftNum = Self.parseStrictDecimal(left[...])
            let rightNum = Self.parseStrictDecimal(right[...])
            switch (leftNum, rightNum) {
            case (let l?, let r?):
                return l < r
            case (_?, nil):
                // Numeric identifiers always have lower precedence than non-numeric identifiers.
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return left < right
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    /// Returns `true` when the remote `(version, build)` represents an upgrade over
    /// the current `(version, build)`. SemVer precedence always wins over build number;
    /// build numbers break ties only when both versions are equal and both builds exist.
    public static func isNewer(
        remoteVersion: SemanticVersion,
        remoteBuild: Int?,
        thanCurrentVersion currentVersion: SemanticVersion,
        currentBuild: Int?
    ) -> Bool {
        if remoteVersion != currentVersion {
            return remoteVersion > currentVersion
        }
        if let remoteBuild, let currentBuild {
            return remoteBuild > currentBuild
        }
        return false
    }

    /// Encodes a skipped version identifier including optional build number (e.g. `"0.3.0+4"` or `"0.3.0"`),
    /// ensuring hotfix builds for the same SemVer are not silently suppressed.
    public static func skippedToken(version: SemanticVersion, build: Int?) -> String {
        if let build, build >= 0 {
            return "\(version.description)+\(build)"
        }
        return version.description
    }

    /// Parses a stored skipped version token into exact `(version, build)` components.
    /// Accepts `"0.3.0+4"`, `"v0.3.0+4"`, or `"0.3.0"`. Rejects leading zeros and malformed strings.
    public static func parseSkippedToken(_ raw: String) -> (version: SemanticVersion, build: Int?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let plusIndex = trimmed.firstIndex(of: "+") {
            let versionPart = String(trimmed[..<plusIndex])
            let buildPart = trimmed[trimmed.index(after: plusIndex)...]
            guard !buildPart.contains("+"),
                  let version = SemanticVersion(string: versionPart),
                  let build = parseStrictDecimal(buildPart)
            else {
                return nil
            }
            return (version, build)
        }

        guard let version = SemanticVersion(string: trimmed) else {
            return nil
        }
        return (version, nil)
    }

    /// Formats a stored skipped token for concise user display (e.g. `"v0.3.0 (Build 4)"` or `"v0.3.0"`).
    public static func formatSkippedTokenForDisplay(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = parseSkippedToken(trimmed) else {
            return trimmed.hasPrefix("v") ? trimmed : "v\(trimmed)"
        }
        if let build = parsed.build {
            return "v\(parsed.version.description) (Build \(build))"
        }
        return "v\(parsed.version.description)"
    }

    /// Parses a SemVer 2.0.0 non-negative integer, rejecting leading zeros such as `"01"` or `"00"`.
    private static func parseStrictDecimal(_ slice: Substring) -> Int? {
        guard !slice.isEmpty else { return nil }
        if slice.count > 1, slice.first == "0" {
            return nil
        }
        for scalar in slice.unicodeScalars {
            guard scalar.value >= 48 && scalar.value <= 57 else { return nil }
        }
        return Int(slice)
    }

    private static func isValidPrereleaseIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        var allDigits = true
        for scalar in value.unicodeScalars {
            let isDigit = (scalar.value >= 48 && scalar.value <= 57) // 0-9
            let isAllowed = isDigit
                || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
                || scalar.value == 45 // -
            if !isAllowed { return false }
            if !isDigit { allDigits = false }
        }
        // Per SemVer 2.0.0 §9: numeric prerelease identifiers MUST NOT include leading zeroes.
        if allDigits && value.count > 1 && value.first == "0" {
            return false
        }
        return true
    }
}

extension SemanticVersion: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = SemanticVersion(string: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid semantic version string: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
