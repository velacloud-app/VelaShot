import CryptoKit
import Dispatch
import Foundation
import XCTest
@testable import VelaShotCore

final class UpdaterTests: XCTestCase {

    private static let sampleValidSHA = String(repeating: "a1b2c3d4", count: 8) // 64 hex chars
    private static let defaultFeedURL = URL(string: "https://velacloud.app/updates/velashot/latest.json")!
    private static let githubDownloadURLString = "https://github.com/velacloud-app/VelaShot/releases/download/v0.3.0/VelaShot_0.3.0_arm64.dmg"

    // MARK: - SemanticVersion & SemVer 2.0.0 Compliance

    func testSemanticVersionParsingLeadingZerosAndComparison() {
        XCTAssertEqual(SemanticVersion(string: "0.2.0"), SemanticVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(SemanticVersion(string: "0.0.0"), SemanticVersion(major: 0, minor: 0, patch: 0))
        XCTAssertEqual(SemanticVersion(string: "v1.10.3"), SemanticVersion(major: 1, minor: 10, patch: 3))
        XCTAssertEqual(SemanticVersion(string: "V2.0.1+build.42"), SemanticVersion(major: 2, minor: 0, patch: 1))
        XCTAssertEqual(
            SemanticVersion(string: "0.3.0-beta.2"),
            SemanticVersion(major: 0, minor: 3, patch: 0, prerelease: ["beta", "2"])
        )
        XCTAssertEqual(
            SemanticVersion(string: "1.0.0-0"),
            SemanticVersion(major: 1, minor: 0, patch: 0, prerelease: ["0"])
        )
        XCTAssertEqual(
            SemanticVersion(string: "1.0.0-01a"),
            SemanticVersion(major: 1, minor: 0, patch: 0, prerelease: ["01a"])
        )

        // Leading zeros in SemVer core segments & numeric prerelease MUST be rejected
        XCTAssertNil(SemanticVersion(string: "01.2.3"))
        XCTAssertNil(SemanticVersion(string: "1.02.3"))
        XCTAssertNil(SemanticVersion(string: "1.2.03"))
        XCTAssertNil(SemanticVersion(string: "00.0.1"))
        XCTAssertNil(SemanticVersion(string: "v01.0.0"))
        XCTAssertNil(SemanticVersion(string: "1.0.0-01"))
        XCTAssertNil(SemanticVersion(string: "1.0.0-alpha.01"))

        // Other invalid strict SemVer strings
        XCTAssertNil(SemanticVersion(string: ""))
        XCTAssertNil(SemanticVersion(string: "1.2"))
        XCTAssertNil(SemanticVersion(string: "1.2.3.4"))
        XCTAssertNil(SemanticVersion(string: "0.2.x"))
        XCTAssertNil(SemanticVersion(string: "-1.0.0"))
        XCTAssertNil(SemanticVersion(string: "1.0.0-"))
        XCTAssertNil(SemanticVersion(string: "1.0.0+"))

        // Numeric SemVer ordering including 0.10.0 > 0.9.0 and prerelease precedence
        XCTAssertGreaterThan(SemanticVersion(string: "0.10.0")!, SemanticVersion(string: "0.9.0")!)
        XCTAssertLessThan(SemanticVersion(string: "0.9.0")!, SemanticVersion(string: "0.10.0")!)
        XCTAssertLessThan(SemanticVersion(string: "0.1.1")!, SemanticVersion(string: "0.2.0")!)
        XCTAssertLessThan(SemanticVersion(string: "0.2.0")!, SemanticVersion(string: "0.10.0")!)
        XCTAssertLessThan(SemanticVersion(string: "0.2.0-alpha")!, SemanticVersion(string: "0.2.0-alpha.1")!)
        XCTAssertLessThan(SemanticVersion(string: "0.2.0-alpha.1")!, SemanticVersion(string: "0.2.0-beta")!)
        XCTAssertLessThan(SemanticVersion(string: "0.2.0-beta.2")!, SemanticVersion(string: "0.2.0-beta.11")!)
        XCTAssertLessThan(SemanticVersion(string: "0.2.0-rc.1")!, SemanticVersion(string: "0.2.0")!)

        // macOS OS version strings
        XCTAssertEqual(SemanticVersion(osVersionString: "15"), SemanticVersion(major: 15, minor: 0, patch: 0))
        XCTAssertEqual(SemanticVersion(osVersionString: "15.0"), SemanticVersion(major: 15, minor: 0, patch: 0))
        XCTAssertEqual(SemanticVersion(osVersionString: "15.4"), SemanticVersion(major: 15, minor: 4, patch: 0))
        XCTAssertEqual(SemanticVersion(osVersionString: "15.4.1"), SemanticVersion(major: 15, minor: 4, patch: 1))
        XCTAssertNil(SemanticVersion(osVersionString: "015.0"))
        XCTAssertNil(SemanticVersion(osVersionString: "macOS 15"))
    }

    func testSemanticVersionBuildAndNilBuildTieBreaking() {
        let v020 = SemanticVersion(major: 0, minor: 2, patch: 0)
        let v021 = SemanticVersion(major: 0, minor: 2, patch: 1)
        let v011 = SemanticVersion(major: 0, minor: 1, patch: 1)

        // Newer SemVer wins regardless of build number (including nil builds)
        XCTAssertTrue(SemanticVersion.isNewer(remoteVersion: v021, remoteBuild: 1, thanCurrentVersion: v020, currentBuild: 99))
        XCTAssertTrue(SemanticVersion.isNewer(remoteVersion: v021, remoteBuild: nil, thanCurrentVersion: v020, currentBuild: 99))
        XCTAssertTrue(SemanticVersion.isNewer(remoteVersion: v021, remoteBuild: 1, thanCurrentVersion: v020, currentBuild: nil))
        XCTAssertFalse(SemanticVersion.isNewer(remoteVersion: v011, remoteBuild: 999, thanCurrentVersion: v020, currentBuild: 3))

        // Equal SemVer breaks ties with build number strictly when BOTH builds are present
        XCTAssertTrue(SemanticVersion.isNewer(remoteVersion: v020, remoteBuild: 4, thanCurrentVersion: v020, currentBuild: 3))
        XCTAssertFalse(SemanticVersion.isNewer(remoteVersion: v020, remoteBuild: 3, thanCurrentVersion: v020, currentBuild: 3))
        XCTAssertFalse(SemanticVersion.isNewer(remoteVersion: v020, remoteBuild: 2, thanCurrentVersion: v020, currentBuild: 3))

        // nil build tie-breaking: missing either or both builds never claims a false update for equal SemVer
        XCTAssertFalse(SemanticVersion.isNewer(remoteVersion: v020, remoteBuild: nil, thanCurrentVersion: v020, currentBuild: 3))
        XCTAssertFalse(SemanticVersion.isNewer(remoteVersion: v020, remoteBuild: 4, thanCurrentVersion: v020, currentBuild: nil))
        XCTAssertFalse(SemanticVersion.isNewer(remoteVersion: v020, remoteBuild: nil, thanCurrentVersion: v020, currentBuild: nil))
    }

    // MARK: - Manifest Decoding ("min_os" Primary + Fallback Aliases & Localized Notes)

    func testManifestDecodingMinOSPrimaryFallbackAliasesAndLocalizedNotes() throws {
        let json = """
        {
          "schema_version": 1,
          "product": "velashot",
          "display_name": "VelaShot",
          "channel": "stable",
          "version": "0.3.0",
          "build": 4,
          "published_at": "2026-12-02T12:00:00Z",
          "min_os": "15.2",
          "min_os_version": "14.0",
          "release_notes": {
            "zh": "新增自动更新与滚动长图性能优化。",
            "en": "Added auto-update and scrolling capture optimizations."
          },
          "homepage_url": "https://velacloud.app/velashot",
          "download_page_url": "https://github.com/velacloud-app/VelaShot/releases/tag/v0.3.0",
          "mandatory": false,
          "platforms": {
            "macos-arm64": {
              "status": "available",
              "url": "https://github.com/velacloud-app/VelaShot/releases/download/v0.3.0/VelaShot_0.3.0_arm64.dmg",
              "sha256": "\(Self.sampleValidSHA.uppercased())",
              "size_bytes": 4200000,
              "format": "dmg",
              "min_os": "15.4",
              "min_os_version": "15.0"
            },
            "macos-x64": {
              "status": "available",
              "url": "https://github.com/velacloud-app/VelaShot/releases/download/v0.3.0/VelaShot_0.3.0_x64.dmg",
              "sha256": "\(Self.sampleValidSHA)",
              "size": 5200000,
              "min_macos_version": "15.1"
            },
            "macos-universal": {
              "status": "available",
              "url": "https://velacloud.app/updates/velashot/VelaShot_0.3.0_universal.dmg",
              "sha256": "\(Self.sampleValidSHA)",
              "size": 5500000,
              "min_os_version": "15.3"
            }
          }
        }
        """

        let manifest = try JSONDecoder().decode(UpdateManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.schemaVersion, 1)
        XCTAssertEqual(manifest.product, "velashot")
        XCTAssertEqual(manifest.displayName, "VelaShot")
        XCTAssertEqual(manifest.channel, "stable")
        XCTAssertEqual(manifest.version, "0.3.0")
        XCTAssertEqual(manifest.build, 4)
        XCTAssertNotNil(manifest.publishedDate)
        XCTAssertEqual(manifest.minOSVersion, "15.2", "\"min_os\" must take precedence over fallback aliases")
        XCTAssertEqual(manifest.platforms["macos-arm64"]?.minOSVersion, "15.4", "Artifact \"min_os\" must take precedence")
        XCTAssertEqual(manifest.platforms["macos-x64"]?.minOSVersion, "15.1", "Fallback \"min_macos_version\" must still decode")
        XCTAssertEqual(manifest.platforms["macos-universal"]?.minOSVersion, "15.3", "Fallback \"min_os_version\" must still decode")
        XCTAssertEqual(manifest.localizedReleaseNotes(for: "zh-Hans"), "新增自动更新与滚动长图性能优化。")
        XCTAssertEqual(manifest.localizedReleaseNotes(for: "en"), "Added auto-update and scrolling capture optimizations.")
        XCTAssertEqual(manifest.platforms["macos-arm64"]?.sizeBytes, 4200000)
        XCTAssertEqual(manifest.platforms["macos-x64"]?.sizeBytes, 5200000)
        XCTAssertEqual(
            manifest.validatedDownloadPageURL?.absoluteString,
            "https://github.com/velacloud-app/VelaShot/releases/tag/v0.3.0"
        )

        // Round-trip encode emits canonical "min_os" key and decodes identically
        let reencoded = try JSONEncoder().encode(manifest)
        let reencodedString = String(decoding: reencoded, as: UTF8.self)
        XCTAssertTrue(reencodedString.contains("\"min_os\""))
        let roundTripped = try JSONDecoder().decode(UpdateManifest.self, from: reencoded)
        XCTAssertEqual(roundTripped, manifest)

        // Architecture selection
        XCTAssertEqual(manifest.selectPlatform(for: .arm64)?.key, "macos-arm64")
        XCTAssertEqual(manifest.selectPlatform(for: .x64)?.key, "macos-x64")

        // Fallback download page URL points to GitHub Releases when manifest omits or gives insecure URLs
        let fallbackManifest = UpdateManifest(
            version: "0.3.0",
            homepageURL: "http://insecure.example.com",
            downloadPageURL: "javascript:alert(1)"
        )
        XCTAssertEqual(
            fallbackManifest.validatedDownloadPageURL?.absoluteString,
            "https://github.com/velacloud-app/VelaShot/releases"
        )

        // Fallback when one language is missing
        let zhOnly = LocalizedReleaseNotes(zh: "仅中文说明", en: nil)
        XCTAssertEqual(zhOnly.localizedText(for: "en"), "仅中文说明")
    }

    func testManifestArchitectureSelectionAndUniversalFallback() {
        let armArtifact = UpdatePlatformArtifact(
            status: .available,
            url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0_arm64.dmg",
            sha256: Self.sampleValidSHA
        )
        let x64Artifact = UpdatePlatformArtifact(
            status: .available,
            url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0_x64.dmg",
            sha256: Self.sampleValidSHA
        )
        let universalArtifact = UpdatePlatformArtifact(
            status: .available,
            url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0_universal.dmg",
            sha256: Self.sampleValidSHA
        )

        // 1. Universal-only manifest serves both arm64 and x64
        let universalOnly = UpdateManifest(
            version: "0.3.0",
            platforms: ["macos-universal": universalArtifact]
        )
        XCTAssertEqual(universalOnly.selectPlatform(for: .arm64)?.key, "macos-universal")
        XCTAssertEqual(universalOnly.selectPlatform(for: .x64)?.key, "macos-universal")

        // 2. Native arch preferred over universal when both available
        let armAndUniversal = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-arm64": armArtifact,
                "macos-universal": universalArtifact
            ]
        )
        XCTAssertEqual(armAndUniversal.selectPlatform(for: .arm64)?.key, "macos-arm64")
        XCTAssertEqual(armAndUniversal.selectPlatform(for: .x64)?.key, "macos-universal")

        // 3. When native arch is coming_soon but universal is available, prefer available universal!
        let comingSoonArmWithUniversal = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(status: .comingSoon),
                "macos-universal": universalArtifact
            ]
        )
        XCTAssertEqual(comingSoonArmWithUniversal.selectPlatform(for: .arm64)?.key, "macos-universal")

        // 4. x64 falls back to macos-x86_64 alias before macos-universal
        let x86Alias = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-x86_64": x64Artifact,
                "macos-universal": universalArtifact
            ]
        )
        XCTAssertEqual(x86Alias.selectPlatform(for: .x64)?.key, "macos-x86_64")

        // 5. x64-only manifest never matches arm64
        let x64Only = UpdateManifest(
            version: "0.3.0",
            platforms: ["macos-x64": x64Artifact]
        )
        XCTAssertNil(x64Only.selectPlatform(for: .arm64))
        XCTAssertEqual(x64Only.selectPlatform(for: .x64)?.key, "macos-x64")
    }

    func testMalformedManifestJSONRejected() {
        let brokenInputs = [
            "{",
            "{}",
            #"{"schema_version": "one", "product": "velashot", "version": "0.2.0"}"#,
            #"{"schema_version": 1, "product": "velashot"}"#
        ]
        for raw in brokenInputs {
            XCTAssertThrowsError(try JSONDecoder().decode(UpdateManifest.self, from: Data(raw.utf8)))
        }
    }

    // MARK: - Security Validation (HTTPS, Trusted Hosts / CDNs, SHA-256)

    func testURLTrustedHostCDNAndDowngradeSecurityValidation() {
        // Allowed HTTPS
        XCTAssertTrue(UpdateSecurityValidator.isAllowedUpdateURL(Self.defaultFeedURL))
        XCTAssertTrue(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: Self.githubDownloadURLString)!))

        // Loopback HTTP allowed strictly for local tests
        XCTAssertTrue(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://127.0.0.1:8080/latest.json")!))
        XCTAssertTrue(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://localhost:9000/latest.json")!))
        XCTAssertTrue(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://[::1]:8080/latest.json")!))

        // Non-loopback HTTP & spoofed loopback hostnames REJECTED
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://velacloud.app/updates/velashot/latest.json")!))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://github.com/velacloud-app/VelaShot/releases")!))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://example.com/latest.json")!))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://localhost.evil.com/latest.json")!))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "http://127.0.0.1.evil.com/latest.json")!))

        // Non-HTTP(S) schemes & embedded credentials REJECTED
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "file:///tmp/latest.json")!))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "ftp://velacloud.app/latest.json")!))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedUpdateURL(URL(string: "https://user:pass@velacloud.app/latest.json")!))

        // Trusted hosts & GitHub release CDN hosts over HTTPS ALLOWED relative to official feed
        let feed = Self.defaultFeedURL
        let trustedDownloads = [
            "https://velacloud.app/updates/velashot/VelaShot_0.3.0.dmg",
            "https://download.velacloud.app/velashot/VelaShot_0.3.0.dmg",
            "https://github.com/velacloud-app/VelaShot/releases/download/v0.3.0/VelaShot_0.3.0.dmg",
            "https://objects.githubusercontent.com/github-production-release-asset-123/VelaShot_0.3.0.dmg",
            "https://release-assets.githubusercontent.com/github-production-release-asset-123/VelaShot_0.3.0.dmg"
        ]
        for urlString in trustedDownloads {
            XCTAssertTrue(
                UpdateSecurityValidator.isAllowedDownloadURL(URL(string: urlString)!, feedURL: feed),
                "Trusted HTTPS host should be allowed: \(urlString)"
            )
        }

        // Untrusted hosts & subdomains REJECTED
        let untrustedDownloads = [
            "https://evil.example.com/VelaShot_0.3.0.dmg",
            "https://other.velacloud.app/velashot/VelaShot_0.3.0.dmg",
            "https://github.com.evil.com/VelaShot_0.3.0.dmg",
            "https://raw.githubusercontent.com/velacloud-app/VelaShot/main/VelaShot.dmg",
            "http://velacloud.app/updates/velashot/VelaShot_0.3.0.dmg",
            "http://github.com/velacloud-app/VelaShot/releases/download/v0.3.0/VelaShot_0.3.0.dmg",
            "http://objects.githubusercontent.com/VelaShot_0.3.0.dmg",
            "http://127.0.0.1:8080/VelaShot_0.3.0.dmg"
        ]
        for urlString in untrustedDownloads {
            XCTAssertFalse(
                UpdateSecurityValidator.isAllowedDownloadURL(URL(string: urlString)!, feedURL: feed),
                "Untrusted or insecure URL MUST be rejected: \(urlString)"
            )
        }

        // Custom HTTPS staging feed allows same host OR trusted HTTPS hosts/CDNs, never unrelated subdomains
        let stagingFeed = URL(string: "https://staging.velacloud.app/velashot/latest.json")!
        XCTAssertTrue(UpdateSecurityValidator.isAllowedDownloadURL(
            URL(string: "https://staging.velacloud.app/velashot/VelaShot.dmg")!,
            feedURL: stagingFeed
        ))
        XCTAssertTrue(UpdateSecurityValidator.isAllowedDownloadURL(
            URL(string: "https://release-assets.githubusercontent.com/asset/VelaShot.dmg")!,
            feedURL: stagingFeed
        ))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedDownloadURL(
            URL(string: "https://other.velacloud.app/velashot/VelaShot.dmg")!,
            feedURL: stagingFeed
        ))

        // Loopback test feed allows exact same loopback host, rejects mismatched loopback host
        let localFeed = URL(string: "http://127.0.0.1:18888/latest.json")!
        XCTAssertTrue(UpdateSecurityValidator.isAllowedDownloadURL(
            URL(string: "http://127.0.0.1:18888/VelaShot.dmg")!,
            feedURL: localFeed
        ))
        XCTAssertFalse(UpdateSecurityValidator.isAllowedDownloadURL(
            URL(string: "http://localhost:18888/VelaShot.dmg")!,
            feedURL: localFeed
        ))
    }

    func testResolveFeedURLFromEnvironment() throws {
        XCTAssertEqual(
            try UpdateSecurityValidator.resolveFeedURL(environment: [:]).absoluteString,
            "https://velacloud.app/updates/velashot/latest.json"
        )
        XCTAssertEqual(
            try UpdateSecurityValidator.resolveFeedURL(environment: [
                UpdateConstants.feedURLEnvironmentKey: "http://127.0.0.1:9999/latest.json"
            ]).absoluteString,
            "http://127.0.0.1:9999/latest.json"
        )
        XCTAssertThrowsError(
            try UpdateSecurityValidator.resolveFeedURL(environment: [
                UpdateConstants.feedURLEnvironmentKey: "http://insecure.example.com/latest.json"
            ])
        ) { error in
            XCTAssertEqual(error as? UpdateError, .insecureURL("http://insecure.example.com/latest.json"))
        }
    }

    func testSHA256FormatValidation() {
        XCTAssertEqual(UpdateSecurityValidator.normalizedSHA256Hex(Self.sampleValidSHA.uppercased()), Self.sampleValidSHA)
        XCTAssertNil(UpdateSecurityValidator.normalizedSHA256Hex(nil))
        XCTAssertNil(UpdateSecurityValidator.normalizedSHA256Hex(""))
        XCTAssertNil(UpdateSecurityValidator.normalizedSHA256Hex("abc123"))
        XCTAssertNil(UpdateSecurityValidator.normalizedSHA256Hex(String(repeating: "z", count: 64)))
        XCTAssertTrue(UpdateSecurityValidator.verifySHA256Match(expected: Self.sampleValidSHA.uppercased(), actual: Self.sampleValidSHA))
        XCTAssertFalse(UpdateSecurityValidator.verifySHA256Match(expected: Self.sampleValidSHA, actual: String(repeating: "0", count: 64)))
    }

    // MARK: - UpdateEvaluator Decisions

    func testEvaluatorNormalAvailableUpToDateAndBuildTieBreaker() throws {
        let manifest = UpdateManifest(
            version: "0.3.0",
            build: 5,
            releaseNotes: LocalizedReleaseNotes(zh: "新功能", en: "New features"),
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(
                    status: .available,
                    url: Self.githubDownloadURLString,
                    sha256: Self.sampleValidSHA,
                    sizeBytes: 3_500_000,
                    format: "dmg",
                    minOSVersion: "15.0"
                )
            ]
        )

        let decision = try UpdateEvaluator.evaluate(
            manifest: manifest,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 15, minor: 2, patch: 0),
            architecture: .arm64
        )
        if case .updateAvailable(let release) = decision {
            XCTAssertEqual(release.version, SemanticVersion(major: 0, minor: 3, patch: 0))
            XCTAssertEqual(release.platformKey, "macos-arm64")
            XCTAssertEqual(release.sha256, Self.sampleValidSHA)
            XCTAssertEqual(release.packageFormat, .dmg)
            XCTAssertEqual(release.skippedToken, "0.3.0+5")
            XCTAssertEqual(release.downloadPageURL?.absoluteString, UpdateConstants.defaultDownloadPageURLString)
        } else {
            XCTFail("Expected updateAvailable, got \(decision)")
        }

        let same = try UpdateEvaluator.evaluate(
            manifest: manifest,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 3, patch: 0),
            currentBuild: 5,
            currentOSVersion: SemanticVersion(major: 15, minor: 2, patch: 0),
            architecture: .arm64
        )
        XCTAssertEqual(same, .upToDate)

        let higherBuild = try UpdateEvaluator.evaluate(
            manifest: manifest,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 3, patch: 0),
            currentBuild: 4,
            currentOSVersion: SemanticVersion(major: 15, minor: 2, patch: 0),
            architecture: .arm64
        )
        if case .updateAvailable = higherBuild {
            // Expected
        } else {
            XCTFail("Expected updateAvailable for newer build, got \(higherBuild)")
        }
    }

    func testEvaluatorVersionLessOrEqualBeforeComingSoon() throws {
        let testOS = SemanticVersion(major: 15, minor: 2, patch: 0)

        // Equal version & same build with coming_soon MUST return .upToDate, NOT .comingSoon!
        let currentComingSoon = UpdateManifest(
            version: "0.2.0",
            build: 3,
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(status: .comingSoon, url: nil, sha256: nil)
            ]
        )
        let sameResult = try UpdateEvaluator.evaluate(
            manifest: currentComingSoon,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )
        XCTAssertEqual(sameResult, .upToDate)

        // Equal version with missing platform entry also returns .upToDate
        let currentMissingPlatform = UpdateManifest(
            version: "0.2.0",
            build: 3,
            platforms: [:]
        )
        let missingSame = try UpdateEvaluator.evaluate(
            manifest: currentMissingPlatform,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )
        XCTAssertEqual(missingSame, .upToDate)

        // Equal version with nil remote build and coming_soon returns .upToDate
        let currentNilBuildComingSoon = UpdateManifest(
            version: "0.2.0",
            build: nil,
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(status: .comingSoon)
            ]
        )
        let nilBuildSame = try UpdateEvaluator.evaluate(
            manifest: currentNilBuildComingSoon,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )
        XCTAssertEqual(nilBuildSame, .upToDate)

        // Newer version with coming_soon returns .comingSoon
        let newerComingSoon = UpdateManifest(
            version: "0.3.0",
            build: 4,
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(status: .comingSoon, url: nil, sha256: nil)
            ]
        )
        let newerResult = try UpdateEvaluator.evaluate(
            manifest: newerComingSoon,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )
        if case .comingSoon(let info) = newerResult {
            XCTAssertEqual(info.version, SemanticVersion(major: 0, minor: 3, patch: 0))
            XCTAssertEqual(info.platformKey, "macos-arm64")
        } else {
            XCTFail("Expected comingSoon, got \(newerResult)")
        }

        // Newer version with missing matching platform (only x64 published, evaluating on arm64) -> .comingSoon
        let x64OnlyManifest = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-x64": UpdatePlatformArtifact(
                    status: .available,
                    url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0_x64.dmg",
                    sha256: Self.sampleValidSHA
                )
            ]
        )
        let missingDecision = try UpdateEvaluator.evaluate(
            manifest: x64OnlyManifest,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )
        if case .comingSoon(let info) = missingDecision {
            XCTAssertNil(info.platformKey)
        } else {
            XCTFail("Expected comingSoon for missing arm64 platform, got \(missingDecision)")
        }
    }

    func testEvaluatorSkipVersionExactSemVerBuildAwarenessMandatoryAndMinOSCheck() throws {
        // Omitted min_os still enforces VelaShot's 15.0 minimum OS baseline
        let defaultMinOSManifest = UpdateManifest(
            version: "0.3.0",
            build: 4,
            platforms: [
                "macos-universal": UpdatePlatformArtifact(
                    status: .available,
                    url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0_universal.zip",
                    sha256: Self.sampleValidSHA
                )
            ]
        )
        let belowBaselineDecision = try UpdateEvaluator.evaluate(
            manifest: defaultMinOSManifest,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 14, minor: 7, patch: 0),
            architecture: .arm64
        )
        if case .incompatibleOS(let required, _) = belowBaselineDecision {
            XCTAssertEqual(required, SemanticVersion(major: 15, minor: 0, patch: 0))
        } else {
            XCTFail("Expected incompatibleOS(15.0.0) when manifest omits min_os on macOS 14.7, got \(belowBaselineDecision)")
        }

        let manifestBuild4 = UpdateManifest(
            version: "0.3.0",
            build: 4,
            mandatory: false,
            platforms: [
                "macos-universal": UpdatePlatformArtifact(
                    status: .available,
                    url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0_universal.zip",
                    sha256: Self.sampleValidSHA,
                    minOSVersion: "16.0"
                )
            ]
        )

        // Explicit min_os check fails on macOS 15.4
        let osDecision = try UpdateEvaluator.evaluate(
            manifest: manifestBuild4,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 15, minor: 4, patch: 0),
            architecture: .arm64
        )
        if case .incompatibleOS(let required, _) = osDecision {
            XCTAssertEqual(required, SemanticVersion(major: 16, minor: 0, patch: 0))
        } else {
            XCTFail("Expected incompatibleOS, got \(osDecision)")
        }

        // Exact SemVer + build token ("0.3.0+4") skips (0.3.0, build 4) in background check
        let skippedExact = try UpdateEvaluator.evaluate(
            manifest: manifestBuild4,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0+4",
            respectSkippedVersion: true
        )
        if case .skipped = skippedExact {} else {
            XCTFail("Expected skipped for exact token 0.3.0+4, got \(skippedExact)")
        }

        // Hotfix build (0.3.0, build 5) MUST NOT be silently suppressed by skipped "0.3.0+4"!
        var manifestHotfixBuild5 = manifestBuild4
        manifestHotfixBuild5.build = 5
        let hotfixDecision = try UpdateEvaluator.evaluate(
            manifest: manifestHotfixBuild5,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0+4",
            respectSkippedVersion: true
        )
        if case .updateAvailable(let rel) = hotfixDecision {
            XCTAssertEqual(rel.build, 5)
        } else {
            XCTFail("Expected hotfix build 5 to surface as updateAvailable, got \(hotfixDecision)")
        }

        // Unbuilt skip token "0.3.0" does NOT suppress built hotfix (0.3.0, build 4),
        // but DOES suppress (0.3.0, build nil)
        let unbuiltAgainstBuilt = try UpdateEvaluator.evaluate(
            manifest: manifestBuild4,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0",
            respectSkippedVersion: true
        )
        if case .updateAvailable = unbuiltAgainstBuilt {} else {
            XCTFail("Expected unbuilt skip token not to suppress build 4, got \(unbuiltAgainstBuilt)")
        }

        var manifestNilBuild = manifestBuild4
        manifestNilBuild.build = nil
        let unbuiltAgainstNil = try UpdateEvaluator.evaluate(
            manifest: manifestNilBuild,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0",
            respectSkippedVersion: true
        )
        if case .skipped = unbuiltAgainstNil {} else {
            XCTFail("Expected skipped for matching nil-build token, got \(unbuiltAgainstNil)")
        }

        // Malformed / leading-zero skipped token never suppresses updates
        let badSkip = try UpdateEvaluator.evaluate(
            manifest: manifestBuild4,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0+04",
            respectSkippedVersion: true
        )
        if case .updateAvailable = badSkip {} else {
            XCTFail("Malformed skipped token must not suppress updates, got \(badSkip)")
        }

        // Manual check ignores skippedVersion
        let manual = try UpdateEvaluator.evaluate(
            manifest: manifestBuild4,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0+4",
            respectSkippedVersion: false
        )
        if case .updateAvailable = manual {} else {
            XCTFail("Expected updateAvailable for manual check, got \(manual)")
        }

        // Mandatory update overrides skippedVersion even in background check
        var mandatoryManifest = manifestBuild4
        mandatoryManifest.mandatory = true
        let forced = try UpdateEvaluator.evaluate(
            manifest: mandatoryManifest,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: SemanticVersion(major: 16, minor: 0, patch: 0),
            architecture: .arm64,
            skippedVersion: "0.3.0+4",
            respectSkippedVersion: true
        )
        if case .updateAvailable = forced {} else {
            XCTFail("Expected updateAvailable for mandatory release, got \(forced)")
        }

        XCTAssertEqual(SemanticVersion.formatSkippedTokenForDisplay("0.3.0+4"), "v0.3.0 (Build 4)")
        XCTAssertEqual(SemanticVersion.formatSkippedTokenForDisplay("0.3.0"), "v0.3.0")
    }

    func testEvaluatorFailClosedOnSecurityViolations() {
        let testOS = SemanticVersion(major: 15, minor: 2, patch: 0)

        let badSchema = UpdateManifest(schemaVersion: 2, version: "0.3.0")
        XCTAssertThrowsError(try UpdateEvaluator.evaluate(
            manifest: badSchema,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS
        )) { XCTAssertEqual($0 as? UpdateError, .unsupportedSchemaVersion(2)) }

        let wrongProduct = UpdateManifest(product: "velaspot", version: "0.3.0")
        XCTAssertThrowsError(try UpdateEvaluator.evaluate(
            manifest: wrongProduct,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS
        )) { XCTAssertEqual($0 as? UpdateError, .productMismatch(expected: "velashot", actual: "velaspot")) }

        let leadingZeroVersion = UpdateManifest(version: "01.2.3")
        XCTAssertThrowsError(try UpdateEvaluator.evaluate(
            manifest: leadingZeroVersion,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS
        )) { XCTAssertEqual($0 as? UpdateError, .invalidVersion("01.2.3")) }

        let badSHA = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(
                    status: .available,
                    url: "https://velacloud.app/updates/velashot/VelaShot_0.3.0.dmg",
                    sha256: "not-a-valid-sha"
                )
            ]
        )
        XCTAssertThrowsError(try UpdateEvaluator.evaluate(
            manifest: badSHA,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )) { XCTAssertEqual($0 as? UpdateError, .invalidChecksumFormat) }

        let httpDownload = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(
                    status: .available,
                    url: "http://velacloud.app/updates/velashot/VelaShot_0.3.0.dmg",
                    sha256: Self.sampleValidSHA
                )
            ]
        )
        XCTAssertThrowsError(try UpdateEvaluator.evaluate(
            manifest: httpDownload,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )) { XCTAssertEqual($0 as? UpdateError, .insecureURL("http://velacloud.app/updates/velashot/VelaShot_0.3.0.dmg")) }

        let evilHost = UpdateManifest(
            version: "0.3.0",
            platforms: [
                "macos-arm64": UpdatePlatformArtifact(
                    status: .available,
                    url: "https://evil.example.com/VelaShot_0.3.0.dmg",
                    sha256: Self.sampleValidSHA
                )
            ]
        )
        XCTAssertThrowsError(try UpdateEvaluator.evaluate(
            manifest: evilHost,
            feedURL: Self.defaultFeedURL,
            currentVersion: SemanticVersion(major: 0, minor: 2, patch: 0),
            currentBuild: 3,
            currentOSVersion: testOS,
            architecture: .arm64
        )) { XCTAssertEqual($0 as? UpdateError, .untrustedDownloadHost(host: "evil.example.com", expectedHost: "velacloud.app")) }
    }

    // MARK: - UpdateFeedClient (Per-Test Isolated Mock URLProtocol)

    func testFeedClientDefaultTimeoutBudgets() {
        let client = UpdateFeedClient()
        XCTAssertEqual(client.manifestIdleTimeoutSeconds, 15)
        XCTAssertEqual(client.manifestResourceTimeoutSeconds, 30)
        XCTAssertEqual(client.downloadIdleTimeoutSeconds, 45)
        XCTAssertEqual(client.downloadResourceTimeoutSeconds, 300)
    }

    func testFeedClientETag304HTTPStatusesAndNetworkErrorMapping() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let validJSON = makeManifestJSON(version: "0.3.0", build: 4)

        // 1. 200 OK with ETag
        mock.setHandler { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "VelaShot/0.2.3 (macOS)")
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"v0.3.0-etag\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data(validJSON.utf8)))
        }

        let first = try await client.fetchManifest(from: Self.defaultFeedURL)
        guard case .updated(let manifest, let etag) = first else {
            XCTFail("Expected .updated response")
            return
        }
        XCTAssertEqual(manifest.version, "0.3.0")
        XCTAssertEqual(etag, "\"v0.3.0-etag\"")

        // 2. Subsequent check sends If-None-Match and receives 304 Not Modified
        mock.setHandler { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"v0.3.0-etag\"")
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"v0.3.0-etag\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        let second = try await client.fetchManifest(from: Self.defaultFeedURL, etag: etag)
        XCTAssertEqual(second, .notModified(etag: "\"v0.3.0-etag\""))

        // 3. Malformed JSON response
        mock.setHandler { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return .success(MockHTTPPayload(response: resp, data: Data("{not valid json".utf8)))
        }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected malformedManifest error")
        } catch let err as UpdateError {
            if case .malformedManifest = err {} else { XCTFail("Unexpected error: \(err)") }
        }

        // 4. HTTP 404 / 500 / 502 / 503 / 520 status mapping
        for statusCode in [404, 500, 502, 503, 520] {
            mock.setHandler { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .success(MockHTTPPayload(response: resp, data: Data("error".utf8)))
            }
            do {
                _ = try await client.fetchManifest(from: Self.defaultFeedURL)
                XCTFail("Expected httpStatus(\(statusCode))")
            } catch let err as UpdateError {
                XCTAssertEqual(err, .httpStatus(statusCode))
            }
        }

        // 5. Offline error
        mock.setHandler { _ in .failure(URLError(.notConnectedToInternet)) }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected networkOffline")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .networkOffline)
        }

        // 6. Timeout error
        mock.setHandler { _ in .failure(URLError(.timedOut)) }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected networkTimeout")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .networkTimeout)
        }
    }

    func testFeedClientRejectsOversizedManifestHeaderAndStreamingBody() async {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let limit = UpdateConstants.maxManifestBytes // 512 KiB

        // 1. Declared Content-Length > 512 KiB rejected immediately on response receipt
        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(limit + 1)"]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data(repeating: 0x20, count: 16)))
        }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected manifestTooLarge when Content-Length exceeds 512 KiB")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .manifestTooLarge(Int64(limit + 1)))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 2. Streaming chunked body without Content-Length exceeding 512 KiB rejected in didReceive data:
        let oversizedStream = Data(repeating: 0x41, count: limit + 64 * 1024)
        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil // Unknown expectedContentLength (-1)
            )!
            return .success(MockHTTPPayload(response: resp, data: oversizedStream, chunkSize: 32 * 1024))
        }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected manifestTooLarge when streamed bytes exceed 512 KiB")
        } catch let err as UpdateError {
            if case .manifestTooLarge(let observed) = err {
                XCTAssertGreaterThan(observed, Int64(limit))
            } else {
                XCTFail("Expected manifestTooLarge, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFeedClientRedirectSecurityTrustedCDNsDowngradeAndHopLimits() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        // 1. Redirect from HTTPS to HTTP -> fail-closed
        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "http://velacloud.app/updates/velashot/latest.json"]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected HTTPS->HTTP redirect to be rejected")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .insecureURL("http://velacloud.app/updates/velashot/latest.json"))
        }

        // 2. Previous-hop HTTPS -> loopback HTTP downgrade blocked even when feedURL is loopback HTTP
        let localFeedURL = URL(string: "http://127.0.0.1:18888/latest.json")!
        XCTAssertEqual(
            UpdateFeedClient.validateRedirect(
                feedURL: localFeedURL,
                previousURL: URL(string: "https://github.com/velacloud-app/VelaShot/releases/download/v0.3.0/VelaShot.dmg"),
                targetURL: URL(string: "http://127.0.0.1:18888/VelaShot.dmg"),
                hopCount: 1,
                maxHops: 5
            ),
            .insecureURL("http://127.0.0.1:18888/VelaShot.dmg")
        )

        // 3. Redirect to untrusted HTTPS host -> fail-closed
        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example.com/latest.json"]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected cross-host redirect to be rejected")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .untrustedDownloadHost(host: "evil.example.com", expectedHost: "velacloud.app"))
        }

        // 4. Trusted GitHub Releases -> objects.githubusercontent.com -> release-assets.githubusercontent.com redirect chain SUCCEEDS
        let cdnTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-cdn-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cdnTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cdnTempDir) }

        let cdnPayload = Data("velashot-github-cdn-payload".utf8)
        let cdnSHA = Self.oneShotCryptoKitSHA256(data: cdnPayload)
        mock.setHandler { request in
            let host = request.url?.host ?? ""
            if host == "github.com" {
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://objects.githubusercontent.com/assets/hop1/VelaShot_0.3.0_arm64.dmg"]
                )!
                return .success(MockHTTPPayload(response: resp, data: Data()))
            } else if host == "objects.githubusercontent.com" {
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://release-assets.githubusercontent.com/assets/final/VelaShot_0.3.0_arm64.dmg"]
                )!
                return .success(MockHTTPPayload(response: resp, data: Data()))
            }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(cdnPayload.count)"]
            )!
            return .success(MockHTTPPayload(response: resp, data: cdnPayload))
        }
        let cdnResult = try await client.downloadArtifact(
            from: URL(string: Self.githubDownloadURLString)!,
            feedURL: Self.defaultFeedURL,
            expectedSHA256: cdnSHA,
            expectedSizeBytes: Int64(cdnPayload.count),
            destinationDirectory: cdnTempDir,
            suggestedFilename: "VelaShot_0.3.0_arm64.dmg",
            sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) },
            onProgress: { _ in }
        )
        XCTAssertEqual(cdnResult.verifiedSHA256, cdnSHA)
        XCTAssertEqual(try Data(contentsOf: cdnResult.fileURL), cdnPayload)

        // 5. Manifest redirect chain of 5 hops succeeds
        let validJSON = makeManifestJSON(version: "0.3.0", build: 4)
        mock.setHandler { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/latest.json") {
                return .success(MockHTTPPayload(
                    response: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://velacloud.app/updates/velashot/hop1.json"])!,
                    data: Data()
                ))
            } else if path.hasSuffix("/hop1.json") {
                return .success(MockHTTPPayload(
                    response: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://velacloud.app/updates/velashot/hop2.json"])!,
                    data: Data()
                ))
            } else if path.hasSuffix("/hop2.json") {
                return .success(MockHTTPPayload(
                    response: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://velacloud.app/updates/velashot/hop3.json"])!,
                    data: Data()
                ))
            } else if path.hasSuffix("/hop3.json") {
                return .success(MockHTTPPayload(
                    response: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://velacloud.app/updates/velashot/hop4.json"])!,
                    data: Data()
                ))
            } else if path.hasSuffix("/hop4.json") {
                return .success(MockHTTPPayload(
                    response: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://velacloud.app/updates/velashot/hop5.json"])!,
                    data: Data()
                ))
            }
            return .success(MockHTTPPayload(
                response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                data: Data(validJSON.utf8)
            ))
        }
        let fiveHopResult = try await client.fetchManifest(from: Self.defaultFeedURL)
        if case .updated(let manifest, _) = fiveHopResult {
            XCTAssertEqual(manifest.version, "0.3.0")
        } else {
            XCTFail("Expected 5 redirect hops to succeed")
        }

        // 6. Manifest redirect chain > 5 hops (6th hop) rejected with tooManyRedirects(5)
        mock.setHandler { request in
            let nextHop: String
            let path = request.url?.path ?? ""
            if let numRange = path.range(of: "hop"),
               let current = Int(path[numRange.upperBound...].replacingOccurrences(of: ".json", with: ""))
            {
                nextHop = "https://velacloud.app/updates/velashot/hop\(current + 1).json"
            } else {
                nextHop = "https://velacloud.app/updates/velashot/hop1.json"
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": nextHop])!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        do {
            _ = try await client.fetchManifest(from: Self.defaultFeedURL)
            XCTFail("Expected > 5 manifest redirects to fail with tooManyRedirects")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .tooManyRedirects(5))
        }

        // 7. Download redirect chain > 5 hops rejected with tooManyRedirects(5)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-redir-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloadURL = URL(string: "https://velacloud.app/updates/velashot/VelaShot_0.3.0.dmg")!
        mock.setHandler { request in
            let path = request.url?.path ?? ""
            let nextHop: String
            if let numRange = path.range(of: "dlhop"),
               let current = Int(path[numRange.upperBound...].replacingOccurrences(of: ".dmg", with: ""))
            {
                nextHop = "https://velacloud.app/updates/velashot/dlhop\(current + 1).dmg"
            } else {
                nextHop = "https://velacloud.app/updates/velashot/dlhop1.dmg"
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": nextHop])!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        do {
            _ = try await client.downloadArtifact(
                from: downloadURL,
                feedURL: Self.defaultFeedURL,
                expectedSHA256: Self.sampleValidSHA,
                destinationDirectory: tempDir,
                suggestedFilename: "VelaShot_0.3.0.dmg",
                sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) },
                onProgress: { _ in }
            )
            XCTFail("Expected > 5 download redirects to fail with tooManyRedirects")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .tooManyRedirects(5))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("VelaShot_0.3.0.dmg").path))
    }

    func testStreamingDownloadSizeMatchAndRealMultiChunkCryptoKitSHA256() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        // Deterministic injectable clock: frozen during rapid burst (< 100 ms throttle interval)
        // so producer-side throttling is 100% deterministic regardless of host CPU load.
        let burstClock = SteppingClock(start: 1_000.0, step: 0.0)
        let client = mock.makeClient(
            progressThrottleInterval: 0.1,
            nowProvider: { burstClock.next() }
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-dl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build a 300 KiB non-repeating binary payload (> 4 x 64 KiB streaming chunks)
        let payloadSize = 300 * 1024
        var bytes = [UInt8](repeating: 0, count: payloadSize)
        for i in 0..<payloadSize {
            bytes[i] = UInt8((i &* 31 &+ (i >> 8) &* 17) & 0xFF)
        }
        let payload = Data(bytes)
        let expectedSHA = Self.oneShotCryptoKitSHA256(data: payload)
        let downloadURL = URL(string: Self.githubDownloadURLString)!

        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(payload.count)"]
            )!
            return .success(MockHTTPPayload(response: resp, data: payload, chunkSize: 16 * 1024))
        }

        // 1. Exact size + real multi-chunk CryptoKit SHA-256 succeeds
        let progressRecorder = ProgressRecorder()
        let result = try await client.downloadArtifact(
            from: downloadURL,
            feedURL: Self.defaultFeedURL,
            expectedSHA256: expectedSHA,
            expectedSizeBytes: Int64(payload.count),
            destinationDirectory: tempDir,
            suggestedFilename: "VelaShot_0.3.0_arm64.dmg",
            sha256Hasher: { fileURL in
                try Self.computeMultiChunkCryptoKitSHA256(at: fileURL)
            },
            onProgress: { progress in
                progressRecorder.record(progress)
            }
        )
        XCTAssertEqual(result.verifiedSHA256, expectedSHA)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: result.fileURL), payload)

        // Verify deterministic producer-side time throttling coalesced the rapid 16 KB chunk burst
        // (first emission + guaranteed final 100% completion only)
        let progressSamples = progressRecorder.snapshot()
        XCTAssertFalse(progressSamples.isEmpty)
        XCTAssertEqual(progressSamples.last?.bytesReceived, Int64(payload.count))
        XCTAssertEqual(progressSamples.last?.percentInt, 100)
        XCTAssertLessThanOrEqual(progressSamples.count, 2, "Deterministic clock (< 0.1s elapsed) must coalesce burst to initial + final 100%")

        // 2. Declared asset.size != actualBytes (shorter than manifest size) fails closed & deletes file!
        let shortSizeDir = tempDir.appendingPathComponent("size-short", isDirectory: true)
        let declaredLarger = Int64(payload.count + 4096)
        do {
            _ = try await client.downloadArtifact(
                from: downloadURL,
                feedURL: Self.defaultFeedURL,
                expectedSHA256: expectedSHA,
                expectedSizeBytes: declaredLarger,
                destinationDirectory: shortSizeDir,
                suggestedFilename: "VelaShot_short.dmg",
                sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) },
                onProgress: { _ in }
            )
            XCTFail("Expected downloadSizeMismatch when actual bytes != manifest asset.size")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .downloadSizeMismatch(expected: declaredLarger, actual: Int64(payload.count)))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: shortSizeDir.appendingPathComponent("VelaShot_short.dmg").path),
            "Mismatched-size download MUST be deleted immediately"
        )

        // 3. Declared asset.size < streamed bytes cancels early with downloadSizeMismatch & deletes file!
        let oversizedDir = tempDir.appendingPathComponent("size-over", isDirectory: true)
        let declaredSmaller: Int64 = 64 * 1024
        do {
            _ = try await client.downloadArtifact(
                from: downloadURL,
                feedURL: Self.defaultFeedURL,
                expectedSHA256: expectedSHA,
                expectedSizeBytes: declaredSmaller,
                destinationDirectory: oversizedDir,
                suggestedFilename: "VelaShot_over.dmg",
                sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) },
                onProgress: { _ in }
            )
            XCTFail("Expected downloadSizeMismatch when stream exceeds manifest asset.size")
        } catch let err as UpdateError {
            if case .downloadSizeMismatch(let expected, let actual) = err {
                XCTAssertEqual(expected, declaredSmaller)
                XCTAssertGreaterThan(actual, declaredSmaller)
            } else {
                XCTFail("Expected downloadSizeMismatch, got \(err)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: oversizedDir.appendingPathComponent("VelaShot_over.dmg").path))

        // 4. 1-bit tamper in the final streaming chunk fails real CryptoKit SHA-256 & deletes file immediately!
        var tamperedBytes = bytes
        tamperedBytes[payloadSize - 1] ^= 0x01
        let tamperedPayload = Data(tamperedBytes)
        let tamperedSHA = Self.oneShotCryptoKitSHA256(data: tamperedPayload)
        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(tamperedPayload.count)"]
            )!
            return .success(MockHTTPPayload(response: resp, data: tamperedPayload, chunkSize: 32 * 1024))
        }
        let mismatchDir = tempDir.appendingPathComponent("mismatch", isDirectory: true)
        do {
            _ = try await client.downloadArtifact(
                from: downloadURL,
                feedURL: Self.defaultFeedURL,
                expectedSHA256: expectedSHA,
                expectedSizeBytes: Int64(payload.count),
                destinationDirectory: mismatchDir,
                suggestedFilename: "VelaShot_tampered.dmg",
                sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) },
                onProgress: { _ in }
            )
            XCTFail("Expected checksumMismatch error")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .checksumMismatch(expected: expectedSHA, actual: tamperedSHA))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: mismatchDir.appendingPathComponent("VelaShot_tampered.dmg").path),
            "Tampered download MUST be deleted immediately on SHA-256 mismatch"
        )

        // 5. Download redirect HTTPS -> HTTP downgrade rejected fail-closed
        mock.setHandler { request in
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "http://objects.githubusercontent.com/VelaShot_0.3.0_arm64.dmg"]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        let redirectDir = tempDir.appendingPathComponent("redirect", isDirectory: true)
        do {
            _ = try await client.downloadArtifact(
                from: downloadURL,
                feedURL: Self.defaultFeedURL,
                expectedSHA256: expectedSHA,
                destinationDirectory: redirectDir,
                suggestedFilename: "VelaShot_redirect.dmg",
                sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) },
                onProgress: { _ in }
            )
            XCTFail("Expected HTTPS->HTTP download redirect to be rejected")
        } catch let err as UpdateError {
            XCTAssertEqual(err, .insecureURL("http://objects.githubusercontent.com/VelaShot_0.3.0_arm64.dmg"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: redirectDir.appendingPathComponent("VelaShot_redirect.dmg").path))
    }

    // MARK: - Headless UpdateStateMachine Lifecycle Tests

    @MainActor
    func testStateMachineInFlightDedupAndPromotion() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let counter = AtomicCounter()
        let validJSON = makeManifestJSON(version: "0.3.0", build: 4)
        let enteredHTTP = DispatchSemaphore(value: 0)
        let releaseHTTP = DispatchSemaphore(value: 0)
        defer { releaseHTTP.signal() }

        mock.setHandler { request in
            counter.increment()
            enteredHTTP.signal()
            _ = releaseHTTP.wait(timeout: .now() + .seconds(5))
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"dedup-v0.3.0\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data(validJSON.utf8)))
        }

        let machine = UpdateStateMachine(
            feedClient: client,
            cacheStore: InMemoryUpdateFeedCacheStore(),
            preferencesStore: InMemoryUpdatePreferencesStore(),
            languageProvider: { "zh-Hans" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL }
        )

        // Start silent background check and wait deterministically until it is mid-flight inside HTTP.
        let task1 = machine.checkForUpdates(userInitiated: false)
        XCTAssertNotNil(task1)

        let reachedHTTP = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredHTTP.wait(timeout: .now() + .seconds(5)) == .success)
            }
        }
        XCTAssertTrue(reachedHTTP, "Silent check must enter HTTP handler before promotion")
        XCTAssertEqual(counter.value(), 1)
        XCTAssertEqual(machine.state, .idle, "Silent check must remain .idle prior to manual promotion")

        // Overlapping silent + manual checks hit true mid-flight deduplication and promote UI state.
        let task2 = machine.checkForUpdates(userInitiated: false)
        let task3 = machine.checkForUpdates(userInitiated: true)
        XCTAssertEqual(machine.state, .checking, "Manual call must promote in-flight silent check to .checking")

        releaseHTTP.signal()

        let r1 = await task1?.value
        let r2 = await task2?.value
        let r3 = await task3?.value
        XCTAssertEqual(r1, true)
        XCTAssertEqual(r2, true)
        XCTAssertEqual(r3, true)
        XCTAssertEqual(counter.value(), 1, "Concurrent checkForUpdates calls MUST deduplicate to a single HTTP fetch")

        if case .updateAvailable(let rel) = machine.state {
            XCTAssertEqual(rel.version, SemanticVersion(major: 0, minor: 3, patch: 0))
            XCTAssertEqual(rel.build, 4)
        } else {
            XCTFail("Expected .updateAvailable, got \(machine.state)")
        }
    }

    @MainActor
    func testStateMachineCancelDownloadAndMandatorySkipGuard() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-cancel-mandatory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data(repeating: 0x5A, count: 64 * 1024)
        let payloadSHA = Self.oneShotCryptoKitSHA256(data: payload)
        let downloadURLString = Self.githubDownloadURLString
        let mandatoryJSON = makeManifestJSON(
            version: "0.3.0",
            build: 8,
            downloadURL: downloadURLString,
            sha256: payloadSHA,
            sizeBytes: Int64(payload.count),
            mandatory: true
        )

        let enteredDownload = DispatchSemaphore(value: 0)
        let releaseDownload = DispatchSemaphore(value: 0)
        defer { releaseDownload.signal() }

        mock.setHandler { request in
            if request.url?.absoluteString == downloadURLString {
                enteredDownload.signal()
                _ = releaseDownload.wait(timeout: .now() + .seconds(5))
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(payload.count)"]
                )!
                return .success(MockHTTPPayload(response: resp, data: payload, chunkSize: 16 * 1024))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return .success(MockHTTPPayload(response: resp, data: Data(mandatoryJSON.utf8)))
        }

        let prefsStore = InMemoryUpdatePreferencesStore()
        let machine = UpdateStateMachine(
            feedClient: client,
            cacheStore: InMemoryUpdateFeedCacheStore(),
            preferencesStore: prefsStore,
            languageProvider: { "en" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL }
        )

        // 1. Fetch mandatory update and confirm skipUpdate(_:) refuses to skip it.
        let checkOK = await machine.checkForUpdates(userInitiated: true)?.value
        XCTAssertEqual(checkOK, true)
        guard case .updateAvailable(let release) = machine.state else {
            return XCTFail("Expected .updateAvailable for mandatory update, got \(machine.state)")
        }
        XCTAssertTrue(release.mandatory)

        machine.skipUpdate(release)
        XCTAssertNil(machine.skippedUpdateVersion, "Mandatory release must NEVER be recorded as skipped")
        XCTAssertNil(prefsStore.load().skippedUpdateVersion)
        XCTAssertEqual(machine.state, .updateAvailable(release), "State must remain .updateAvailable after refusing mandatory skip")

        // 2. Start download, deterministically pause mid-flight, and cancel cleanly via cancelDownload().
        let downloadTask = machine.downloadUpdate(
            destinationDirectory: tempDir,
            sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) }
        )
        XCTAssertNotNil(downloadTask)

        let reachedDownload = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredDownload.wait(timeout: .now() + .seconds(5)) == .success)
            }
        }
        XCTAssertTrue(reachedDownload, "Download must enter HTTP handler before cancellation")
        if case .downloading(let activeRelease, _) = machine.state {
            XCTAssertEqual(activeRelease, release)
        } else {
            XCTFail("Expected .downloading state mid-flight, got \(machine.state)")
        }

        machine.cancelDownload()
        XCTAssertEqual(machine.state, .updateAvailable(release), "cancelDownload() must restore .updateAvailable immediately")

        releaseDownload.signal()
        await downloadTask?.value
        XCTAssertEqual(machine.state, .updateAvailable(release), "State must remain .updateAvailable after cancelled download settles")
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(remainingFiles.isEmpty, "Cancelled download must not leave output files behind")
    }

    @MainActor
    func testStateMachinePersistentETag304FeedURLInvalidationAnd304WithoutCache() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let suiteName = "app.velacloud.velashot.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cacheStore = UserDefaultsUpdateFeedCacheStore(userDefaults: defaults)
        let prefsStore = UserDefaultsUpdatePreferencesStore(userDefaults: defaults)

        let validJSON = makeManifestJSON(version: "0.3.0", build: 4)

        // 1. First controller instance fetches 200 OK + ETag and persists to UserDefaults
        mock.setHandler { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"persisted-etag-1\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data(validJSON.utf8)))
        }

        let machine1 = UpdateStateMachine(
            feedClient: client,
            cacheStore: cacheStore,
            preferencesStore: prefsStore,
            languageProvider: { "zh-Hans" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL }
        )
        let ok1 = await machine1.checkForUpdates(userInitiated: true)?.value
        XCTAssertEqual(ok1, true)
        XCTAssertNotNil(cacheStore.load(), "Feed cache must be persisted in UserDefaults")

        // 2. Second controller instance (simulating app restart) sends persisted ETag and handles 304 seamlessly
        mock.setHandler { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"persisted-etag-1\"")
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 304,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"persisted-etag-1\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }

        let machine2 = UpdateStateMachine(
            feedClient: client,
            cacheStore: cacheStore,
            preferencesStore: prefsStore,
            languageProvider: { "zh-Hans" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL }
        )
        let ok2 = await machine2.checkForUpdates(userInitiated: true)?.value
        XCTAssertEqual(ok2, true)
        if case .updateAvailable(let rel) = machine2.state {
            XCTAssertEqual(rel.version, SemanticVersion(major: 0, minor: 3, patch: 0))
        } else {
            XCTFail("Expected .updateAvailable restored from persisted 304 cache, got \(machine2.state)")
        }

        // 3. Third controller instance with a DIFFERENT feedURL invalidates persisted ETag!
        let altFeedURL = URL(string: "https://staging.velacloud.app/velashot/latest.json")!
        let altJSON = makeManifestJSON(
            version: "0.4.0",
            build: 7,
            downloadURL: "https://staging.velacloud.app/velashot/VelaShot_0.4.0.dmg"
        )
        mock.setHandler { request in
            XCTAssertNil(
                request.value(forHTTPHeaderField: "If-None-Match"),
                "Changing feedURL MUST invalidate persisted ETag"
            )
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"staging-etag\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data(altJSON.utf8)))
        }

        let machine3 = UpdateStateMachine(
            feedClient: client,
            cacheStore: cacheStore,
            preferencesStore: prefsStore,
            languageProvider: { "zh-Hans" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { altFeedURL }
        )
        let ok3 = await machine3.checkForUpdates(userInitiated: true)?.value
        XCTAssertEqual(ok3, true)
        if case .updateAvailable(let rel) = machine3.state {
            XCTAssertEqual(rel.version, SemanticVersion(major: 0, minor: 4, patch: 0))
        } else {
            XCTFail("Expected .updateAvailable for alternate feed, got \(machine3.state)")
        }

        // 4. 304 without any cached manifest fails closed after retrying once without ETag
        let emptyStore = InMemoryUpdateFeedCacheStore()
        let retryCounter = AtomicCounter()
        mock.setHandler { request in
            retryCounter.increment()
            let resp = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: nil)!
            return .success(MockHTTPPayload(response: resp, data: Data()))
        }
        let machine4 = UpdateStateMachine(
            feedClient: client,
            cacheStore: emptyStore,
            preferencesStore: InMemoryUpdatePreferencesStore(),
            languageProvider: { "zh-Hans" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL }
        )
        let ok4 = await machine4.checkForUpdates(userInitiated: true)?.value
        XCTAssertEqual(ok4, false)
        XCTAssertEqual(retryCounter.value(), 2, "304 without cache should retry once without ETag then fail closed")
        if case .failed = machine4.state {} else {
            XCTFail("Expected .failed state on repeated 304 without cache, got \(machine4.state)")
        }
    }

    @MainActor
    func testStateMachineSkipUnskipImmediateReEvaluationAndReadyToInstallPreservation() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-sm-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data(repeating: 0x3C, count: 96 * 1024)
        let payloadSHA = Self.oneShotCryptoKitSHA256(data: payload)
        let downloadURLString = Self.githubDownloadURLString
        let validJSON = makeManifestJSON(
            version: "0.3.0",
            build: 4,
            downloadURL: downloadURLString,
            sha256: payloadSHA,
            sizeBytes: Int64(payload.count)
        )

        let requestCounter = AtomicCounter()
        mock.setHandler { request in
            requestCounter.increment()
            if request.url?.absoluteString == downloadURLString {
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Length": "\(payload.count)"]
                )!
                return .success(MockHTTPPayload(response: resp, data: payload, chunkSize: 32 * 1024))
            }
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["ETag": "\"v0.3.0-b4\""]
            )!
            return .success(MockHTTPPayload(response: resp, data: Data(validJSON.utf8)))
        }

        let prefsStore = InMemoryUpdatePreferencesStore()
        let machine = UpdateStateMachine(
            feedClient: client,
            cacheStore: InMemoryUpdateFeedCacheStore(),
            preferencesStore: prefsStore,
            languageProvider: { "zh-Hans" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 0) },
            currentBuildProvider: { 3 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL }
        )

        // 1. Check -> updateAvailable
        _ = await machine.checkForUpdates(userInitiated: true)?.value
        guard case .updateAvailable(let release) = machine.state else {
            XCTFail("Expected .updateAvailable, got \(machine.state)")
            return
        }
        XCTAssertEqual(requestCounter.value(), 1)

        // 2. Skip -> stores exact "0.3.0+4" token and transitions to .idle
        machine.skipUpdate(release)
        XCTAssertEqual(prefsStore.load().skippedUpdateVersion, "0.3.0+4")
        XCTAssertEqual(machine.skippedUpdateVersion, "0.3.0+4")
        XCTAssertEqual(machine.state, .idle)

        // 3. Unskip (clearSkippedVersion) -> IMMEDIATELY re-evaluates cached manifest straight to .updateAvailable
        // without issuing any network call!
        machine.clearSkippedVersion()
        XCTAssertNil(prefsStore.load().skippedUpdateVersion)
        XCTAssertEqual(requestCounter.value(), 1, "clearSkippedVersion() must re-evaluate cached manifest without extra network call")
        if case .updateAvailable(let restored) = machine.state {
            XCTAssertEqual(restored.version, release.version)
            XCTAssertEqual(restored.build, release.build)
        } else {
            XCTFail("Expected immediate transition to .updateAvailable on clearSkippedVersion(), got \(machine.state)")
        }

        // 4. Download update -> reaches .readyToInstall
        await machine.downloadUpdate(
            destinationDirectory: tempDir,
            sha256Hasher: { try Self.computeMultiChunkCryptoKitSHA256(at: $0) }
        )?.value

        guard case .readyToInstall(let readyRelease, let downloadedURL, let verifiedSHA) = machine.state else {
            XCTFail("Expected .readyToInstall, got \(machine.state)")
            return
        }
        XCTAssertEqual(readyRelease.version, release.version)
        XCTAssertEqual(verifiedSHA, payloadSHA)
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadedURL.path))
        let countBeforeRecheck = requestCounter.value()

        // 5. Neither silent nor manual checkForUpdates clobbers .readyToInstall!
        XCTAssertNil(machine.checkForUpdates(userInitiated: false))
        XCTAssertNil(machine.checkForUpdates(userInitiated: true))
        XCTAssertEqual(requestCounter.value(), countBeforeRecheck)
        if case .readyToInstall(_, let stillURL, let stillSHA) = machine.state {
            XCTAssertEqual(stillURL, downloadedURL)
            XCTAssertEqual(stillSHA, payloadSHA)
        } else {
            XCTFail(".readyToInstall MUST NOT be clobbered by checkForUpdates, got \(machine.state)")
        }
    }

    @MainActor
    func testStateMachineDifferentiatesCheckVsDownloadTimeoutErrorContext() async throws {
        let mock = MockHTTPContext()
        defer { mock.unregister() }
        let client = mock.makeClient()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-timeout-ctx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logRecorder = LogRecorder()
        let machine = UpdateStateMachine(
            feedClient: client,
            cacheStore: InMemoryUpdateFeedCacheStore(),
            preferencesStore: InMemoryUpdatePreferencesStore(),
            languageProvider: { "en" },
            currentVersionProvider: { SemanticVersion(major: 0, minor: 2, patch: 2) },
            currentBuildProvider: { 5 },
            currentOSVersionProvider: { SemanticVersion(major: 15, minor: 2, patch: 0) },
            architectureProvider: { .arm64 },
            feedURLProvider: { Self.defaultFeedURL },
            logHandler: { level, category, message in
                logRecorder.record(level: level, category: category, message: message)
            },
            contextualErrorFormatter: { error, context, _ in
                if case UpdateError.networkTimeout = error {
                    return context == .download ? "download-timeout" : "check-timeout"
                }
                return "other:\(context)"
            }
        )

        // 1. Check timeout emits `.check` context
        mock.setHandler { _ in .failure(URLError(.timedOut)) }
        _ = await machine.checkForUpdates(userInitiated: true)?.value
        if case .failed(let msg, let rel, _) = machine.state {
            XCTAssertEqual(msg, "check-timeout")
            XCTAssertNil(rel)
        } else {
            XCTFail("Expected .failed on check timeout, got \(machine.state)")
        }

        // 2. Successful check -> download timeout emits `.download` context
        let downloadURLString = Self.githubDownloadURLString
        let manifestJSON = makeManifestJSON(version: "0.3.0", build: 6, downloadURL: downloadURLString)
        mock.setHandler { request in
            if request.url?.absoluteString == downloadURLString {
                return .failure(URLError(.timedOut))
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return .success(MockHTTPPayload(response: resp, data: Data(manifestJSON.utf8)))
        }
        _ = await machine.checkForUpdates(userInitiated: true)?.value
        await machine.downloadUpdate(
            destinationDirectory: tempDir,
            sha256Hasher: { _ in Self.sampleValidSHA }
        )?.value
        if case .failed(let msg, let rel, _) = machine.state {
            XCTAssertEqual(msg, "download-timeout")
            XCTAssertEqual(rel?.version, SemanticVersion(major: 0, minor: 3, patch: 0))
        } else {
            XCTFail("Expected .failed on download timeout, got \(machine.state)")
        }

        let logs = logRecorder.snapshot()
        XCTAssertTrue(logs.contains(where: { $0.level == .warning && $0.category == "updater" }))
        XCTAssertTrue(logs.contains(where: { $0.level == .error && $0.category == "updater" }))
    }

    func testUpdatePreferencesStoreRoundTripAndIntervalNormalization() throws {
        let suiteName = "app.velacloud.velashot.prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsUpdatePreferencesStore(userDefaults: defaults)
        XCTAssertEqual(store.load(), UpdatePreferences())

        let checkDate = Date(timeIntervalSince1970: 1_764_300_000)
        store.update { prefs in
            prefs.skippedUpdateVersion = "0.3.0+4"
            prefs.lastUpdateCheckAt = checkDate
            prefs.checkIntervalHours = 72
        }

        let reloaded = store.load()
        XCTAssertEqual(reloaded.skippedUpdateVersion, "0.3.0+4")
        XCTAssertEqual(reloaded.lastUpdateCheckAt?.timeIntervalSince1970 ?? 0, checkDate.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(reloaded.checkIntervalHours, 72)

        // Zero or negative check intervals normalize back to 24h; huge values clamp to 30 days
        store.update { $0.checkIntervalHours = 0 }
        XCTAssertEqual(store.load().checkIntervalHours, UpdateConstants.defaultCheckIntervalHours)
        store.update { $0.checkIntervalHours = 99_999 }
        XCTAssertEqual(store.load().checkIntervalHours, 24 * 30)

        store.clear()
        XCTAssertEqual(store.load(), UpdatePreferences())
    }

    // MARK: - App Bundle, Strict CFBundleExecutable, Mach-O Header & Install Target Validation

    func testBundleValidatorStrictExecutableMachOAndInstallTarget() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-bundle-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Valid 64-bit Mach-O .app bundle passes
        let validApp = try makeFakeAppBundle(
            in: tempDir,
            name: "VelaShot.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleMachO64Header
        )
        let validated = try UpdateBundleValidator.validateExtractedAppBundle(at: validApp)
        XCTAssertEqual(validated.bundleIdentifier, "app.velacloud.velashot")
        XCTAssertEqual(validated.shortVersion, "0.3.0")
        XCTAssertEqual(UpdateBundleValidator.findAppBundle(in: tempDir)?.standardizedFileURL, validApp.standardizedFileURL)
        XCTAssertEqual(
            UpdateBundleValidator.inspectInstallTarget(bundleURL: validApp),
            .writableAppBundle(validApp.resolvingSymlinksInPath().standardizedFileURL)
        )

        // 2. Valid Universal Fat Mach-O .app bundle passes
        let fatApp = try makeFakeAppBundle(
            in: tempDir,
            name: "VelaShotFat.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleFatMachOHeader
        )
        XCTAssertNoThrow(try UpdateBundleValidator.validateExtractedAppBundle(at: fatApp))

        // 3. Depth-2 nested VelaShot.app discovery (e.g., ZIP wrapping a top-level folder)
        let nestedDir = tempDir.appendingPathComponent("nested-zip-root/VelaShot-0.3.0", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedApp = try makeFakeAppBundle(
            in: nestedDir,
            name: "VelaShot.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleMachO64Header
        )
        XCTAssertEqual(
            UpdateBundleValidator.findAppBundle(in: tempDir.appendingPathComponent("nested-zip-root", isDirectory: true))?.standardizedFileURL,
            nestedApp.standardizedFileURL
        )

        // 4. Shell script (non-Mach-O) rejected fail-closed!
        let scriptApp = try makeFakeAppBundle(
            in: tempDir,
            name: "Script.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Data("#!/bin/sh\nexit 0\n".utf8)
        )
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: scriptApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle for shell script executable, got \(error)")
            }
        }

        // 5. Path traversal / slash in CFBundleExecutable rejected fail-closed!
        for maliciousExec in ["", "../evil", "sub/VelaShot", "..", ".", " VelaShot"] {
            let badExecApp = try makeFakeAppBundle(
                in: tempDir,
                name: "BadExec-\(UUID().uuidString).app",
                bundleID: UpdateConstants.expectedBundleIdentifier,
                executableName: maliciousExec,
                executablePayload: nil
            )
            XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: badExecApp)) { error in
                if case UpdateError.invalidAppBundle = error {} else {
                    XCTFail("Expected invalidAppBundle for executable '\(maliciousExec)', got \(error)")
                }
            }
        }

        // 6. Symlink inside Contents/MacOS/ escaping outside Contents/MacOS/ rejected fail-closed!
        let outsideMachO = tempDir.appendingPathComponent("outside-macho")
        try Self.sampleMachO64Header.write(to: outsideMachO)
        let symlinkApp = try makeFakeAppBundle(
            in: tempDir,
            name: "SymlinkEscape.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: nil
        )
        let symlinkPath = symlinkApp.appendingPathComponent("Contents/MacOS/VelaShot")
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: outsideMachO)
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: symlinkApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle for escaping symlink executable, got \(error)")
            }
        }

        // 7. Mismatched CFBundleIdentifier rejected fail-closed
        let evilApp = try makeFakeAppBundle(
            in: tempDir,
            name: "Evil.app",
            bundleID: "com.evil.impostor",
            executableName: "Evil",
            executablePayload: Self.sampleMachO64Header
        )
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: evilApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle, got \(error)")
            }
        }

        // 8. Missing executable rejected fail-closed
        let brokenApp = try makeFakeAppBundle(
            in: tempDir,
            name: "Broken.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: nil
        )
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: brokenApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle, got \(error)")
            }
        }

        // 9. Non-.app & translocated targets detected safely
        let bareBinary = tempDir.appendingPathComponent("VelaShot")
        XCTAssertEqual(
            UpdateBundleValidator.inspectInstallTarget(bundleURL: bareBinary),
            .notAppBundle(bareBinary.resolvingSymlinksInPath().standardizedFileURL)
        )
        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/UUID/d/VelaShot.app")
        XCTAssertEqual(
            UpdateBundleValidator.inspectInstallTarget(bundleURL: translocated),
            .translocated(translocated.resolvingSymlinksInPath().standardizedFileURL)
        )
    }

    func testBundleValidatorRejectsSymlinkEscapesAndChecksInstallTargetWritability() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("velashot-symlink-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let outsideDir = tempDir.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let realOutsideApp = try makeFakeAppBundle(
            in: outsideDir,
            name: "VelaShot.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleMachO64Header
        )

        // 1. Symlinked .app at extract root rejected by both findAppBundle and validateExtractedAppBundle
        let extractRoot1 = tempDir.appendingPathComponent("extract-app-symlink", isDirectory: true)
        try fm.createDirectory(at: extractRoot1, withIntermediateDirectories: true)
        let symlinkedApp = extractRoot1.appendingPathComponent("VelaShot.app")
        try fm.createSymbolicLink(at: symlinkedApp, withDestinationURL: realOutsideApp)
        XCTAssertNil(UpdateBundleValidator.findAppBundle(in: extractRoot1), "findAppBundle must reject symlinked .app bundles")
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: symlinkedApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle for symlinked .app, got \(error)")
            }
        }

        // 2. Depth-2 symlinked wrapper directory escaping extract root rejected by findAppBundle
        let extractRoot2 = tempDir.appendingPathComponent("extract-dir-symlink", isDirectory: true)
        try fm.createDirectory(at: extractRoot2, withIntermediateDirectories: true)
        let symlinkedWrapper = extractRoot2.appendingPathComponent("Wrapper")
        try fm.createSymbolicLink(at: symlinkedWrapper, withDestinationURL: outsideDir)
        XCTAssertNil(UpdateBundleValidator.findAppBundle(in: extractRoot2), "findAppBundle must reject depth-2 symlink escape")

        // 3. Symlinked Contents directory rejected fail-closed by both findAppBundle and validateExtractedAppBundle
        let extractRoot3 = tempDir.appendingPathComponent("extract-contents-symlink", isDirectory: true)
        let symlinkContentsApp = extractRoot3.appendingPathComponent("VelaShot.app", isDirectory: true)
        try fm.createDirectory(at: symlinkContentsApp, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: symlinkContentsApp.appendingPathComponent("Contents"),
            withDestinationURL: realOutsideApp.appendingPathComponent("Contents")
        )
        XCTAssertNil(UpdateBundleValidator.findAppBundle(in: extractRoot3), "findAppBundle must reject .app with symlinked Contents")
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: symlinkContentsApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle for symlinked Contents, got \(error)")
            }
        }

        // 4. Symlinked Contents/Info.plist rejected fail-closed
        let symlinkPlistApp = try makeFakeAppBundle(
            in: tempDir,
            name: "SymlinkPlist.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleMachO64Header
        )
        let plistPath = symlinkPlistApp.appendingPathComponent("Contents/Info.plist")
        try fm.removeItem(at: plistPath)
        try fm.createSymbolicLink(
            at: plistPath,
            withDestinationURL: realOutsideApp.appendingPathComponent("Contents/Info.plist")
        )
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: symlinkPlistApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle for symlinked Info.plist, got \(error)")
            }
        }

        // 5. Symlinked Contents/MacOS directory rejected fail-closed
        let symlinkMacOSApp = try makeFakeAppBundle(
            in: tempDir,
            name: "SymlinkMacOS.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleMachO64Header
        )
        let macOSPath = symlinkMacOSApp.appendingPathComponent("Contents/MacOS")
        try fm.removeItem(at: macOSPath)
        try fm.createSymbolicLink(
            at: macOSPath,
            withDestinationURL: realOutsideApp.appendingPathComponent("Contents/MacOS")
        )
        XCTAssertThrowsError(try UpdateBundleValidator.validateExtractedAppBundle(at: symlinkMacOSApp)) { error in
            if case UpdateError.invalidAppBundle = error {} else {
                XCTFail("Expected invalidAppBundle for symlinked Contents/MacOS, got \(error)")
            }
        }

        // 6. inspectInstallTarget resolves symlinked install target and checks target writability itself
        let targetLink = tempDir.appendingPathComponent("LinkedVelaShot.app")
        try fm.createSymbolicLink(at: targetLink, withDestinationURL: realOutsideApp)
        XCTAssertEqual(
            UpdateBundleValidator.inspectInstallTarget(bundleURL: targetLink),
            .writableAppBundle(realOutsideApp.resolvingSymlinksInPath().standardizedFileURL)
        )

        let readOnlyApp = try makeFakeAppBundle(
            in: tempDir,
            name: "ReadOnly.app",
            bundleID: UpdateConstants.expectedBundleIdentifier,
            executableName: "VelaShot",
            executablePayload: Self.sampleMachO64Header
        )
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyApp.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyApp.path) }
        XCTAssertEqual(
            UpdateBundleValidator.inspectInstallTarget(bundleURL: readOnlyApp),
            .readOnlyLocation(readOnlyApp.resolvingSymlinksInPath().standardizedFileURL)
        )
    }

    // MARK: - Self-Update Termination Policy & Atomic Swap Helper Hardening

    func testSwapHelperPolicyTimingAndProductionScriptContracts() throws {
        // Timing contract: modal dismiss + settle < off-main hard watchdog < adaptive helper wait (30s)
        XCTAssertEqual(UpdateSwapHelper.hardExitWatchdogSeconds, 4.5, accuracy: 0.001)
        XCTAssertEqual(UpdateSwapHelper.modalDismissTimeoutSeconds, 0.6, accuracy: 0.001)
        XCTAssertEqual(UpdateSwapHelper.modalSettleDelayNanoseconds, 50_000_000)
        XCTAssertEqual(UpdateSwapHelper.helperFastWaitTicks, 20)
        XCTAssertEqual(UpdateSwapHelper.helperFastWaitTickSeconds, 0.05, accuracy: 0.0001)
        XCTAssertEqual(UpdateSwapHelper.helperSlowWaitTicks, 145)
        XCTAssertEqual(UpdateSwapHelper.helperSlowWaitTickSeconds, 0.2, accuracy: 0.0001)
        XCTAssertEqual(UpdateSwapHelper.helperWaitMaxTicks, 165)
        XCTAssertEqual(UpdateSwapHelper.helperWaitTimeoutSeconds, 30.0, accuracy: 0.001)
        XCTAssertEqual(UpdateSwapHelper.loggerTag, "VelaShotUpdater")
        XCTAssertLessThan(
            UpdateSwapHelper.modalDismissTimeoutSeconds + Double(UpdateSwapHelper.modalSettleDelayNanoseconds) / 1_000_000_000.0,
            UpdateSwapHelper.hardExitWatchdogSeconds
        )
        XCTAssertLessThan(UpdateSwapHelper.hardExitWatchdogSeconds, UpdateSwapHelper.helperWaitTimeoutSeconds)

        // Direct /usr/bin/nohup invocation (zero `/bin/sh -c "nohup ... &"` wrapper masking spawn failures)
        XCTAssertEqual(UpdateSwapHelper.nohupExecutablePath, "/usr/bin/nohup")
        let preStaged = UpdateSwapHelper.preStagedSiblingURL(
            for: URL(fileURLWithPath: "/Applications/VelaShot.app"),
            token: "test-token"
        )
        XCTAssertEqual(preStaged.path, "/Applications/.VelaShot.app.incoming-test-token")

        let args = UpdateSwapHelper.detachedLauncherArguments(
            helperScriptPath: "/tmp/stage/apply-update.sh",
            parentPID: 4242,
            targetAppPath: "/Applications/VelaShot.app",
            preStagedAppPath: preStaged.path,
            stagingRootPath: "/tmp/stage",
            downloadedFilePath: "/tmp/cache/VelaShot_0.2.3.dmg"
        )
        XCTAssertEqual(args, [
            "/bin/sh",
            "/tmp/stage/apply-update.sh",
            "4242",
            "/Applications/VelaShot.app",
            "/Applications/.VelaShot.app.incoming-test-token",
            "/tmp/stage",
            "/tmp/cache/VelaShot_0.2.3.dmg"
        ])

        // Home path redaction masks both standard and APFS Data-volume home prefixes
        XCTAssertEqual(
            UpdateSwapHelper.redactHomePaths(
                in: "Failed staging /Users/alice/Downloads/VelaShot.dmg and /System/Volumes/Data/Users/alice/Library/Caches",
                homeDirectory: "/Users/alice"
            ),
            "Failed staging ~/Downloads/VelaShot.dmg and ~/Library/Caches"
        )

        let script = UpdateSwapHelper.atomicSwapHelperScript

        // Production script must be syntactically valid POSIX /bin/sh
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("velashot-sh-syntax-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptURL = tempDir.appendingPathComponent("apply-update.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let syntaxCheck = try runShellCommand("/bin/sh", arguments: ["-n", scriptURL.path])
        XCTAssertEqual(syntaxCheck.exitCode, 0, "apply-update.sh must pass /bin/sh -n syntax check: \(syntaxCheck.stderr)")

        // Hardened signal & cleanup traps, digits-only PID guard, collision-guarded backup, builtin kill adaptive polling, pure O(1) mv, touch, open retry+fallback, background lsregister
        XCTAssertTrue(script.contains("trap '' HUP"))
        XCTAssertTrue(script.contains("trap cleanup_on_exit EXIT"))
        XCTAssertTrue(script.contains("case \"$PARENT_PID\" in"))
        XCTAssertTrue(script.contains("''|*[!0-9]*) exit 1;;"))
        XCTAssertTrue(script.contains("BACKUP_APP=\"${PARENT_DIR}/.${APP_NAME}.backup.$$.$(/bin/date +%s)\""))
        XCTAssertTrue(script.contains("[ ! -e \"$BACKUP_APP\" ]"))
        XCTAssertTrue(script.contains("while kill -0 \"$PARENT_PID\" 2>/dev/null; do"))
        XCTAssertFalse(script.contains("/bin/kill"), "Must use shell builtin kill instead of forking /bin/kill")
        XCTAssertFalse(script.contains("/usr/bin/ditto"), "Bundle is pre-staged before exit; swap script must be pure O(1) mv")
        XCTAssertTrue(script.contains("/bin/sleep 0.05"))
        XCTAssertTrue(script.contains("/bin/sleep 0.2"))
        XCTAssertTrue(script.contains("-ge 165"))
        XCTAssertTrue(script.contains("/usr/bin/touch \"$TARGET_APP\""))
        XCTAssertTrue(script.contains("/usr/bin/open -n \"$TARGET_APP\""))
        XCTAssertTrue(script.contains("/usr/bin/open \"$TARGET_APP\""))
        XCTAssertTrue(script.contains("lsregister -f \"$TARGET_APP\""))
        XCTAssertTrue(script.contains("if [ \"$RELAUNCHED\" -eq 1 ]; then"))

        // Background lsregister must appear AFTER open relaunch attempts
        let openFallbackRange = try XCTUnwrap(script.range(of: "/usr/bin/open \"$TARGET_APP\""))
        let lsregisterRange = try XCTUnwrap(script.range(of: "lsregister -f \"$TARGET_APP\""))
        XCTAssertLessThan(openFallbackRange.lowerBound, lsregisterRange.lowerBound)

        // Must use /usr/bin/logger -t VelaShotUpdater and never log private filesystem paths
        XCTAssertTrue(script.contains("/usr/bin/logger -t VelaShotUpdater"))
        let forbiddenLoggedVars = [
            "$TARGET_APP", "${TARGET_APP}",
            "$STAGED_APP", "${STAGED_APP}",
            "$STAGING_ROOT", "${STAGING_ROOT}",
            "$DOWNLOADED_FILE", "${DOWNLOADED_FILE}",
            "$INCOMING_APP", "${INCOMING_APP}",
            "$BACKUP_APP", "${BACKUP_APP}",
            "$PARENT_DIR", "${PARENT_DIR}"
        ]
        for line in script.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("log_event ") else { continue }
            for forbidden in forbiddenLoggedVars {
                XCTAssertFalse(
                    trimmed.contains(forbidden),
                    "log_event must never emit private path variable \(forbidden): \(trimmed)"
                )
            }
        }
    }

    func testAtomicSwapScriptSuccessFallbackRelaunchFailureTimeoutAndRollback() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("velashot-swap-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let toolsDir = root.appendingPathComponent("tools", isDirectory: true)
        try fm.createDirectory(at: toolsDir, withIntermediateDirectories: true)

        func writeExecutableScript(_ name: String, content: String) throws -> URL {
            let url = toolsDir.appendingPathComponent(name)
            try content.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }

        func makeLoggerStub(logFile: URL) throws -> URL {
            try writeExecutableScript(
                "logger-\(UUID().uuidString).sh",
                content: """
                #!/bin/sh
                printf '%s\\n' "$*" >> "\(logFile.path)"
                """
            )
        }

        func findBackupBundles(in appsDir: URL) throws -> [URL] {
            let items = try fm.contentsOfDirectory(at: appsDir, includingPropertiesForKeys: nil)
            return items.filter { $0.lastPathComponent.hasPrefix(".VelaShot.app.backup.") }
        }

        func createScenarioDirs(name: String) throws -> (
            appsDir: URL,
            targetApp: URL,
            preStagedApp: URL,
            stagingRoot: URL,
            downloadedArchive: URL
        ) {
            let caseDir = root.appendingPathComponent(name, isDirectory: true)
            let appsDir = caseDir.appendingPathComponent("Apps", isDirectory: true)
            let stagingRoot = caseDir.appendingPathComponent("Staging", isDirectory: true)
            try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

            let targetApp = appsDir.appendingPathComponent("VelaShot.app", isDirectory: true)
            try fm.createDirectory(at: targetApp, withIntermediateDirectories: true)
            try Data("old-0.2.2".utf8).write(to: targetApp.appendingPathComponent("marker.txt"))

            // Pre-stage hidden sibling `.app` directly on the target directory's volume before exit
            let preStagedApp = UpdateSwapHelper.preStagedSiblingURL(for: targetApp, token: name)
            try fm.createDirectory(at: preStagedApp, withIntermediateDirectories: true)
            try Data("new-0.2.3".utf8).write(to: preStagedApp.appendingPathComponent("marker.txt"))

            let downloadedArchive = caseDir.appendingPathComponent("VelaShot_0.2.3.dmg")
            try Data("verified-dmg-bytes".utf8).write(to: downloadedArchive)

            return (appsDir, targetApp, preStagedApp, stagingRoot, downloadedArchive)
        }

        // Obtain a guaranteed already-exited PID by spawning /usr/bin/true and waiting for exit
        let exitedProc = Process()
        exitedProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exitedProc.run()
        let deadPID = exitedProc.processIdentifier
        exitedProc.waitUntilExit()

        // 1. Happy path: pre-staged O(1) mv + open -n succeed -> target swapped, backup/staging/archive all cleaned
        do {
            let s = try createScenarioDirs(name: "success")
            let logFile = root.appendingPathComponent("success.log")
            let openCapture = root.appendingPathComponent("success-open.txt")
            let loggerStub = try makeLoggerStub(logFile: logFile)
            let openStub = try writeExecutableScript(
                "open-ok.sh",
                content: """
                #!/bin/sh
                printf '%s\\n' "$*" >> "\(openCapture.path)"
                exit 0
                """
            )
            let scriptText = UpdateSwapHelper.makeScriptForTesting(
                loggerCommand: loggerStub.path,
                openCommand: openStub.path
            )
            let scriptURL = s.stagingRoot.appendingPathComponent("apply-update.sh")
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                String(deadPID),
                s.targetApp.path,
                s.preStagedApp.path,
                s.stagingRoot.path,
                s.downloadedArchive.path
            ])
            XCTAssertEqual(res.exitCode, 0, "Expected swap success, stderr: \(res.stderr)")
            XCTAssertEqual(try String(contentsOf: s.targetApp.appendingPathComponent("marker.txt"), encoding: .utf8), "new-0.2.3")
            XCTAssertFalse(fm.fileExists(atPath: s.preStagedApp.path))
            XCTAssertFalse(fm.fileExists(atPath: s.stagingRoot.path), "Staging root must be cleaned up")
            XCTAssertTrue(try findBackupBundles(in: s.appsDir).isEmpty, "Backup bundle must be removed after relaunch succeeds")
            XCTAssertFalse(fm.fileExists(atPath: s.downloadedArchive.path), "Downloaded archive must be deleted after relaunch succeeds")
            XCTAssertEqual(
                try String(contentsOf: openCapture, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                "-n \(s.targetApp.path)"
            )
            let logs = try String(contentsOf: logFile, encoding: .utf8)
            XCTAssertTrue(logs.contains("-t VelaShotUpdater Waiting for previous instance to exit"))
            XCTAssertTrue(logs.contains("-t VelaShotUpdater Atomic bundle swap and relaunch succeeded"))
            XCTAssertFalse(logs.contains(root.path), "Logs must never leak private filesystem paths")
        }

        // 2. Fallback path: open -n fails twice, fallback `/usr/bin/open "$TARGET_APP"` succeeds -> clean swap & cleanup
        do {
            let s = try createScenarioDirs(name: "open-fallback")
            let logFile = root.appendingPathComponent("open-fallback.log")
            let openCapture = root.appendingPathComponent("open-fallback-calls.txt")
            let loggerStub = try makeLoggerStub(logFile: logFile)
            let openFallbackStub = try writeExecutableScript(
                "open-fallback.sh",
                content: """
                #!/bin/sh
                printf '%s\\n' "$*" >> "\(openCapture.path)"
                if [ "$1" = "-n" ]; then
                    exit 1
                fi
                exit 0
                """
            )
            let scriptText = UpdateSwapHelper.makeScriptForTesting(
                relaunchRetryDelayLiteral: "0.01",
                loggerCommand: loggerStub.path,
                openCommand: openFallbackStub.path
            )
            let scriptURL = s.stagingRoot.appendingPathComponent("apply-update.sh")
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                String(deadPID),
                s.targetApp.path,
                s.preStagedApp.path,
                s.stagingRoot.path,
                s.downloadedArchive.path
            ])
            XCTAssertEqual(res.exitCode, 0, "Fallback open without -n must succeed")
            let calls = try String(contentsOf: openCapture, encoding: .utf8)
                .split(separator: "\n")
                .map(String.init)
            XCTAssertEqual(calls, [
                "-n \(s.targetApp.path)",
                "-n \(s.targetApp.path)",
                s.targetApp.path
            ])
            XCTAssertTrue(try findBackupBundles(in: s.appsDir).isEmpty)
            XCTAssertFalse(fm.fileExists(atPath: s.downloadedArchive.path))
            XCTAssertFalse(fm.fileExists(atPath: s.stagingRoot.path))
            let logs = try String(contentsOf: logFile, encoding: .utf8)
            XCTAssertTrue(logs.contains("falling back to open"))
            XCTAssertTrue(logs.contains("Atomic bundle swap and relaunch succeeded"))
            XCTAssertFalse(logs.contains(root.path))
        }

        // 3. Relaunch failure: mv succeeds but all open attempts fail -> BOTH backup bundle AND downloaded archive preserved!
        do {
            let s = try createScenarioDirs(name: "open-fail")
            let logFile = root.appendingPathComponent("open-fail.log")
            let loggerStub = try makeLoggerStub(logFile: logFile)
            let openFailStub = try writeExecutableScript(
                "open-fail.sh",
                content: """
                #!/bin/sh
                exit 1
                """
            )
            let scriptText = UpdateSwapHelper.makeScriptForTesting(
                relaunchRetryDelayLiteral: "0.01",
                loggerCommand: loggerStub.path,
                openCommand: openFailStub.path
            )
            let scriptURL = s.stagingRoot.appendingPathComponent("apply-update.sh")
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                String(deadPID),
                s.targetApp.path,
                s.preStagedApp.path,
                s.stagingRoot.path,
                s.downloadedArchive.path
            ])
            XCTAssertNotEqual(res.exitCode, 0)
            XCTAssertTrue(fm.fileExists(atPath: s.downloadedArchive.path), "Downloaded archive MUST be preserved when relaunch fails")
            XCTAssertEqual(try Data(contentsOf: s.downloadedArchive), Data("verified-dmg-bytes".utf8))
            let backups = try findBackupBundles(in: s.appsDir)
            XCTAssertEqual(backups.count, 1, "Backup bundle MUST be preserved when relaunch fails")
            if let backup = backups.first {
                XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("marker.txt"), encoding: .utf8), "old-0.2.2")
            }
            XCTAssertFalse(fm.fileExists(atPath: s.stagingRoot.path))
            let logs = try String(contentsOf: logFile, encoding: .utf8)
            XCTAssertTrue(logs.contains("relaunch failed; preserving backup bundle and update archive"))
            XCTAssertFalse(logs.contains(root.path))
        }

        // 4. Parent PID wait timeout -> target untouched, unswapped pre-staged sibling + staging cleaned, archive preserved
        do {
            let s = try createScenarioDirs(name: "timeout")
            let logFile = root.appendingPathComponent("timeout.log")
            let loggerStub = try makeLoggerStub(logFile: logFile)
            let openStub = try writeExecutableScript("open-never.sh", content: "#!/bin/sh\nexit 0\n")
            let scriptText = UpdateSwapHelper.makeScriptForTesting(
                fastWaitTicks: 2,
                fastWaitIntervalLiteral: "0.02",
                slowWaitIntervalLiteral: "0.02",
                maxWaitTicks: 3,
                loggerCommand: loggerStub.path,
                openCommand: openStub.path
            )
            let scriptURL = s.stagingRoot.appendingPathComponent("apply-update.sh")
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["10"]
            try sleeper.run()
            defer {
                if sleeper.isRunning {
                    sleeper.terminate()
                    sleeper.waitUntilExit()
                }
            }

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                String(sleeper.processIdentifier),
                s.targetApp.path,
                s.preStagedApp.path,
                s.stagingRoot.path,
                s.downloadedArchive.path
            ])
            XCTAssertNotEqual(res.exitCode, 0)
            XCTAssertEqual(try String(contentsOf: s.targetApp.appendingPathComponent("marker.txt"), encoding: .utf8), "old-0.2.2")
            XCTAssertFalse(fm.fileExists(atPath: s.preStagedApp.path), "EXIT trap must clean unswapped pre-staged sibling on timeout")
            XCTAssertTrue(fm.fileExists(atPath: s.downloadedArchive.path), "Downloaded archive MUST be preserved on wait timeout")
            XCTAssertFalse(fm.fileExists(atPath: s.stagingRoot.path))
            let logs = try String(contentsOf: logFile, encoding: .utf8)
            XCTAssertTrue(logs.contains("Timed out waiting for previous instance to exit"))
            XCTAssertFalse(logs.contains(root.path))
        }

        // 5. Atomic mv failure triggers immediate rollback, cleans pre-staged sibling & staging, and preserves archive
        do {
            let s = try createScenarioDirs(name: "rollback")
            let logFile = root.appendingPathComponent("rollback.log")
            let mvCountFile = root.appendingPathComponent("mv-count.txt")
            let openMarker = root.appendingPathComponent("rollback-open-called.txt")
            let loggerStub = try makeLoggerStub(logFile: logFile)
            let openStub = try writeExecutableScript(
                "open-rollback.sh",
                content: """
                #!/bin/sh
                touch "\(openMarker.path)"
                exit 0
                """
            )
            // Fail strictly on the 2nd mv (INCOMING -> TARGET), succeed on 1st (TARGET -> BACKUP) and 3rd (BACKUP -> TARGET)
            let mvFailSecondStub = try writeExecutableScript(
                "mv-fail-second.sh",
                content: """
                #!/bin/sh
                COUNT=0
                if [ -f "\(mvCountFile.path)" ]; then
                    COUNT="$(/bin/cat "\(mvCountFile.path)")"
                fi
                COUNT=$((COUNT + 1))
                printf '%s' "$COUNT" > "\(mvCountFile.path)"
                if [ "$COUNT" -eq 2 ]; then
                    exit 1
                fi
                exec /bin/mv "$@"
                """
            )
            let scriptText = UpdateSwapHelper.makeScriptForTesting(
                loggerCommand: loggerStub.path,
                mvCommand: mvFailSecondStub.path,
                openCommand: openStub.path
            )
            let scriptURL = s.stagingRoot.appendingPathComponent("apply-update.sh")
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                String(deadPID),
                s.targetApp.path,
                s.preStagedApp.path,
                s.stagingRoot.path,
                s.downloadedArchive.path
            ])
            XCTAssertNotEqual(res.exitCode, 0)
            XCTAssertEqual(
                try String(contentsOf: s.targetApp.appendingPathComponent("marker.txt"), encoding: .utf8),
                "old-0.2.2",
                "Target bundle MUST be rolled back to previous bundle on mv failure"
            )
            XCTAssertFalse(fm.fileExists(atPath: s.preStagedApp.path), "EXIT trap must clean unswapped incoming sibling after rollback")
            XCTAssertFalse(fm.fileExists(atPath: openMarker.path), "open must not run after rollback")
            XCTAssertTrue(fm.fileExists(atPath: s.downloadedArchive.path), "Downloaded archive MUST be preserved after rollback")
            XCTAssertFalse(fm.fileExists(atPath: s.stagingRoot.path))
            let logs = try String(contentsOf: logFile, encoding: .utf8)
            XCTAssertTrue(logs.contains("Atomic bundle swap failed; rolling back to previous bundle"))
            XCTAssertTrue(logs.contains("Rollback to previous bundle succeeded; update archive preserved"))
            XCTAssertFalse(logs.contains(root.path))
        }
    }

    func testAtomicSwapScriptHandlesSpacesInPathsAndRejectsInvalidParentPID() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("velashot swap spaces \(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let toolsDir = root.appendingPathComponent("my tools", isDirectory: true)
        try fm.createDirectory(at: toolsDir, withIntermediateDirectories: true)

        func writeTool(_ name: String, content: String) throws -> URL {
            let url = toolsDir.appendingPathComponent(name)
            try content.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url
        }

        let exitedProc = Process()
        exitedProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exitedProc.run()
        let deadPID = exitedProc.processIdentifier
        exitedProc.waitUntilExit()

        // 1. Paths with spaces in apps dir, bundle name, staging dir, and downloaded archive succeed cleanly
        do {
            let appsDir = root.appendingPathComponent("My Applications", isDirectory: true)
            let stagingRoot = root.appendingPathComponent("My Staging Dir", isDirectory: true)
            try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

            let targetApp = appsDir.appendingPathComponent("Vela Shot.app", isDirectory: true)
            try fm.createDirectory(at: targetApp, withIntermediateDirectories: true)
            try Data("old-spaced".utf8).write(to: targetApp.appendingPathComponent("marker.txt"))

            let preStagedApp = UpdateSwapHelper.preStagedSiblingURL(for: targetApp, token: "space token")
            try fm.createDirectory(at: preStagedApp, withIntermediateDirectories: true)
            try Data("new-spaced".utf8).write(to: preStagedApp.appendingPathComponent("marker.txt"))

            let downloadedArchive = root.appendingPathComponent("Vela Shot 0.3.0.dmg")
            try Data("spaced-archive".utf8).write(to: downloadedArchive)

            let openCapture = root.appendingPathComponent("open capture.txt")
            let loggerStub = try writeTool("my logger.sh", content: "#!/bin/sh\nexit 0\n")
            let openStub = try writeTool(
                "my open.sh",
                content: """
                #!/bin/sh
                printf '%s\\n' "$*" >> "\(openCapture.path)"
                exit 0
                """
            )

            let scriptText = UpdateSwapHelper.makeScriptForTesting(
                loggerCommand: loggerStub.path,
                openCommand: openStub.path
            )
            let scriptURL = stagingRoot.appendingPathComponent("apply update.sh")
            try scriptText.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                String(deadPID),
                targetApp.path,
                preStagedApp.path,
                stagingRoot.path,
                downloadedArchive.path
            ])
            XCTAssertEqual(res.exitCode, 0, "Swap with spaces in paths must succeed, stderr: \(res.stderr)")
            XCTAssertEqual(try String(contentsOf: targetApp.appendingPathComponent("marker.txt"), encoding: .utf8), "new-spaced")
            XCTAssertFalse(fm.fileExists(atPath: preStagedApp.path))
            XCTAssertFalse(fm.fileExists(atPath: stagingRoot.path))
            XCTAssertFalse(fm.fileExists(atPath: downloadedArchive.path))
            XCTAssertEqual(
                try String(contentsOf: openCapture, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                "-n \(targetApp.path)"
            )
        }

        // 2. Non-numeric, empty, zero, negative, or injection-like PARENT_PID fails fast without touching files
        for badPID in ["", "abc", "-1", "0", "123; echo pwned", "12 34"] {
            let caseDir = root.appendingPathComponent("bad-pid-\(UUID().uuidString)", isDirectory: true)
            let appsDir = caseDir.appendingPathComponent("Apps", isDirectory: true)
            let stagingRoot = caseDir.appendingPathComponent("Staging", isDirectory: true)
            try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

            let targetApp = appsDir.appendingPathComponent("VelaShot.app", isDirectory: true)
            try fm.createDirectory(at: targetApp, withIntermediateDirectories: true)
            try Data("untouched".utf8).write(to: targetApp.appendingPathComponent("marker.txt"))

            let preStagedApp = UpdateSwapHelper.preStagedSiblingURL(for: targetApp, token: "badpid")
            try fm.createDirectory(at: preStagedApp, withIntermediateDirectories: true)
            let downloadedArchive = caseDir.appendingPathComponent("VelaShot.dmg")
            try Data("archive".utf8).write(to: downloadedArchive)

            let loggerStub = try writeTool("logger-\(UUID().uuidString).sh", content: "#!/bin/sh\nexit 0\n")
            let openStub = try writeTool("open-\(UUID().uuidString).sh", content: "#!/bin/sh\nexit 0\n")
            let scriptURL = stagingRoot.appendingPathComponent("apply-update.sh")
            try UpdateSwapHelper.makeScriptForTesting(
                loggerCommand: loggerStub.path,
                openCommand: openStub.path
            ).write(to: scriptURL, atomically: true, encoding: .utf8)

            let res = try runShellCommand("/bin/sh", arguments: [
                scriptURL.path,
                badPID,
                targetApp.path,
                preStagedApp.path,
                stagingRoot.path,
                downloadedArchive.path
            ])
            XCTAssertNotEqual(res.exitCode, 0, "Invalid PARENT_PID '\(badPID)' must be rejected")
            XCTAssertEqual(try String(contentsOf: targetApp.appendingPathComponent("marker.txt"), encoding: .utf8), "untouched")
            XCTAssertTrue(fm.fileExists(atPath: preStagedApp.path))
            XCTAssertTrue(fm.fileExists(atPath: stagingRoot.path))
            XCTAssertTrue(fm.fileExists(atPath: downloadedArchive.path))
        }
    }

    // MARK: - Test Helpers

    private static let sampleMachO64Header = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01])
    private static let sampleFatMachOHeader = Data([0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x02])

    private func runShellCommand(_ executable: String, arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let group = DispatchGroup()
        let outHandle = UncheckedSendableBox(outPipe.fileHandleForReading)
        let errHandle = UncheckedSendableBox(errPipe.fileHandleForReading)

        try proc.run()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outHandle.value.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errHandle.value.readDataToEndOfFile())
            group.leave()
        }

        group.wait()
        proc.waitUntilExit()
        return (
            proc.terminationStatus,
            String(decoding: outBox.get(), as: UTF8.self),
            String(decoding: errBox.get(), as: UTF8.self)
        )
    }

    private func makeManifestJSON(
        version: String,
        build: Int,
        downloadURL: String = UpdaterTests.githubDownloadURLString,
        sha256: String = UpdaterTests.sampleValidSHA,
        sizeBytes: Int64? = nil,
        mandatory: Bool = false
    ) -> String {
        let sizeField = sizeBytes.map { ", \"size_bytes\": \($0)" } ?? ""
        return """
        {
          "schema_version": 1,
          "product": "velashot",
          "version": "\(version)",
          "build": \(build),
          "min_os": "15.0",
          "mandatory": \(mandatory ? "true" : "false"),
          "platforms": {
            "macos-arm64": {
              "status": "available",
              "url": "\(downloadURL)",
              "sha256": "\(sha256)"\(sizeField)
            }
          }
        }
        """
    }

    private func makeFakeAppBundle(
        in directory: URL,
        name: String,
        bundleID: String,
        executableName: String,
        executablePayload: Data?
    ) throws -> URL {
        let appURL = directory.appendingPathComponent(name, isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": executableName,
            "CFBundleShortVersionString": "0.3.0",
            "CFBundleVersion": "4"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        if let executablePayload, !executableName.isEmpty, !executableName.contains("/") {
            let execURL = macOS.appendingPathComponent(executableName)
            try executablePayload.write(to: execURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
        }
        return appURL
    }

    private static func oneShotCryptoKitSHA256(data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func computeMultiChunkCryptoKitSHA256(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var chunkCount = 0
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            chunkCount += 1
        }
        XCTAssertGreaterThanOrEqual(chunkCount, 1)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Thread-Safe Per-Test Isolated Mock URLProtocol & Utilities

private struct MockHTTPPayload: Sendable {
    let response: HTTPURLResponse
    let data: Data
    let chunkSize: Int

    init(response: HTTPURLResponse, data: Data, chunkSize: Int = 32 * 1024) {
        self.response = response
        self.data = data
        self.chunkSize = max(1, chunkSize)
    }
}

private final class MockHTTPContext: @unchecked Sendable {
    let token: String = UUID().uuidString

    func setHandler(_ handler: @escaping MockUpdaterURLProtocol.Handler) {
        MockUpdaterURLProtocol.register(token: token, handler: handler)
    }

    func unregister() {
        MockUpdaterURLProtocol.unregister(token: token)
    }

    func makeClient(
        progressThrottleInterval: TimeInterval = UpdateFeedClient.progressThrottleIntervalSeconds,
        nowProvider: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> UpdateFeedClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockUpdaterURLProtocol.self]
        cfg.httpAdditionalHeaders = [MockUpdaterURLProtocol.tokenHeader: token]
        return UpdateFeedClient(
            sessionConfiguration: cfg,
            manifestIdleTimeoutSeconds: 5,
            manifestResourceTimeoutSeconds: 10,
            downloadIdleTimeoutSeconds: 10,
            downloadResourceTimeoutSeconds: 20,
            progressThrottleInterval: progressThrottleInterval,
            nowProvider: nowProvider
        )
    }
}

private final class SteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval
    private let step: TimeInterval

    init(start: TimeInterval = 0, step: TimeInterval = 0.001) {
        self.current = start
        self.step = step
    }

    func next() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        let value = current
        current += step
        return value
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) {
        lock.lock()
        data = value
        lock.unlock()
    }

    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) {
        self.value = value
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UpdateDownloadProgress] = []

    func record(_ progress: UpdateDownloadProgress) {
        lock.lock()
        entries.append(progress)
        lock.unlock()
    }

    func snapshot() -> [UpdateDownloadProgress] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class LogRecorder: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        let level: UpdateLogLevel
        let category: String
        let message: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(level: UpdateLogLevel, category: String, message: String) {
        lock.lock()
        entries.append(Entry(level: level, category: category, message: message))
        lock.unlock()
    }

    func snapshot() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class MockUpdaterURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> Result<MockHTTPPayload, Error>
    static let tokenHeader = "X-VelaShot-Mock-Token"

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func register(token: String, handler: @escaping Handler) {
        lock.lock()
        handlers[token] = handler
        lock.unlock()
    }

    static func unregister(token: String) {
        lock.lock()
        handlers.removeValue(forKey: token)
        lock.unlock()
    }

    private static func handler(for token: String) -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[token]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private let stopLock = NSLock()
    private var isStopped = false

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: Self.tokenHeader),
              let activeHandler = Self.handler(for: token)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let result = activeHandler(request)
        stopLock.lock()
        let alreadyStopped = isStopped
        stopLock.unlock()
        if alreadyStopped { return }

        switch result {
        case .success(let payload):
            let response = payload.response
            if (300...399).contains(response.statusCode),
               let location = response.value(forHTTPHeaderField: "Location"),
               let redirectURL = URL(string: location, relativeTo: request.url)?.absoluteURL
            {
                var redirectedRequest = request
                redirectedRequest.url = redirectURL
                redirectedRequest.setValue(token, forHTTPHeaderField: Self.tokenHeader)
                client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
                return
            }

            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !payload.data.isEmpty {
                var offset = 0
                while offset < payload.data.count {
                    stopLock.lock()
                    let stopped = isStopped
                    stopLock.unlock()
                    if stopped { return }

                    let end = min(offset + payload.chunkSize, payload.data.count)
                    client?.urlProtocol(self, didLoad: payload.data[offset..<end])
                    offset = end
                }
            }

            stopLock.lock()
            let stopped = isStopped
            stopLock.unlock()
            if !stopped {
                client?.urlProtocolDidFinishLoading(self)
            }

        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        stopLock.lock()
        isStopped = true
        stopLock.unlock()
    }
}
