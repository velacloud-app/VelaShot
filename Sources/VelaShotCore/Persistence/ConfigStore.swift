import Foundation

public extension ShotConfig {
    /// Default application configuration.
    static let `default` = ShotConfig()
}

/// Detailed outcome of loading `ShotConfig` from disk.
public struct ConfigLoadResult: Equatable, Sendable {
    public let config: ShotConfig
    public let didFallbackFromCorruptFile: Bool
    public let backupCorruptURL: URL?

    public init(
        config: ShotConfig,
        didFallbackFromCorruptFile: Bool = false,
        backupCorruptURL: URL? = nil
    ) {
        self.config = config
        self.didFallbackFromCorruptFile = didFallbackFromCorruptFile
        self.backupCorruptURL = backupCorruptURL
    }
}

/// Atomic JSON persistence store for `ShotConfig` with corrupt-file preservation and safe default fallback.
public struct ConfigStore: Sendable {
    public static let defaultFileName = "config.json"

    public let directoryURL: URL
    public let configURL: URL

    public static var defaultDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VelaShot", isDirectory: true)
    }

    public init(
        directoryURL: URL = ConfigStore.defaultDirectoryURL,
        fileName: String = ConfigStore.defaultFileName
    ) {
        self.directoryURL = directoryURL
        self.configURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    public init(configURL: URL) {
        self.configURL = configURL
        self.directoryURL = configURL.deletingLastPathComponent()
    }

    /// Loads `ShotConfig` from disk, safely falling back to `.default` if missing or corrupt.
    public func load() -> ShotConfig {
        loadWithStatus().config
    }

    /// Loads `ShotConfig` from disk and reports whether a corrupt file was moved aside to `.corrupt`.
    public func loadWithStatus() -> ConfigLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: configURL.path) else {
            return ConfigLoadResult(config: .default, didFallbackFromCorruptFile: false, backupCorruptURL: nil)
        }

        do {
            let data = try Data(contentsOf: configURL)
            let decoded = try JSONDecoder().decode(ShotConfig.self, from: data)
            return ConfigLoadResult(config: decoded, didFallbackFromCorruptFile: false, backupCorruptURL: nil)
        } catch {
            let backupURL = preserveCorruptFile(using: fm)
            return ConfigLoadResult(
                config: .default,
                didFallbackFromCorruptFile: true,
                backupCorruptURL: backupURL
            )
        }
    }

    /// Atomically writes `config` to disk via a same-directory temporary file and atomic replacement.
    public func save(_ config: ShotConfig) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)

        let tmpURL = directoryURL.appendingPathComponent(
            ".\(configURL.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )

        do {
            try data.write(to: tmpURL, options: [])
            if fm.fileExists(atPath: configURL.path) {
                _ = try fm.replaceItemAt(
                    configURL,
                    withItemAt: tmpURL,
                    backupItemName: nil,
                    options: [.usingNewMetadataOnly]
                )
            } else {
                try fm.moveItem(at: tmpURL, to: configURL)
            }
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
    }

    private func preserveCorruptFile(using fm: FileManager) -> URL? {
        let corruptURL = configURL.appendingPathExtension("corrupt")
        do {
            if fm.fileExists(atPath: corruptURL.path) {
                try fm.removeItem(at: corruptURL)
            }
            try fm.moveItem(at: configURL, to: corruptURL)
            return corruptURL
        } catch {
            return nil
        }
    }
}
