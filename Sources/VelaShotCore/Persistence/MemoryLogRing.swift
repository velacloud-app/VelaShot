import Foundation

/// Severity levels for in-memory diagnostic logs.
public enum LogLevel: String, Codable, CaseIterable, Equatable, Hashable, Comparable, Sendable {
    case debug
    case info
    case warning
    case error

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warning: return 2
        case .error: return 3
        }
    }

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Redacted diagnostic log entry held strictly in memory.
public struct LogEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let level: LogLevel
    public let category: String
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        category: String,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }
}

/// Thread-safe, strictly in-memory bounded ring buffer for redacted diagnostic events.
/// PRIVACY INVARIANT: Never persists logs to disk and always redacts `/Users/<name>` paths to `~`.
public final class MemoryLogRing: @unchecked Sendable {
    public static let defaultCapacity = 300

    private static let homePathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"/Users/[^/\s"'\)\],;:<>]+"#,
        options: [.caseInsensitive]
    )

    public let capacity: Int

    private let lock = NSLock()
    private var storage: [LogEntry?]
    private var writeIndex: Int = 0
    private var storedCount: Int = 0

    public init(capacity: Int = MemoryLogRing.defaultCapacity) {
        let safeCap = max(1, capacity)
        self.capacity = safeCap
        self.storage = Array(repeating: nil, count: safeCap)
    }

    /// Redacts macOS home directory prefixes (`/Users/<name>`) to `~`.
    public static func redact(_ text: String) -> String {
        guard let regex = homePathRegex, !text.isEmpty else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "~")
    }

    /// Appends a log entry with automatic home-path redaction.
    public func log(
        _ level: LogLevel,
        category: String = "general",
        _ message: String,
        timestamp: Date = Date()
    ) {
        let redactedCategory = Self.redact(category)
        let redactedMessage = Self.redact(message)
        let entry = LogEntry(
            timestamp: timestamp,
            level: level,
            category: redactedCategory,
            message: redactedMessage
        )

        lock.lock()
        storage[writeIndex] = entry
        writeIndex = (writeIndex + 1) % capacity
        if storedCount < capacity {
            storedCount += 1
        }
        lock.unlock()
    }

    public func debug(_ message: String, category: String = "general") {
        log(.debug, category: category, message)
    }

    public func info(_ message: String, category: String = "general") {
        log(.info, category: category, message)
    }

    public func warning(_ message: String, category: String = "general") {
        log(.warning, category: category, message)
    }

    public func error(_ message: String, category: String = "general") {
        log(.error, category: category, message)
    }

    /// Number of entries currently stored in the ring (`0...capacity`).
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCount
    }

    /// Returns stored entries in chronological order (oldest first), optionally filtered by `minLevel`.
    public func entries(minLevel: LogLevel? = nil) -> [LogEntry] {
        lock.lock()
        let currentCount = storedCount
        let startIndex = currentCount < capacity ? 0 : writeIndex
        var ordered: [LogEntry] = []
        ordered.reserveCapacity(currentCount)
        for i in 0..<currentCount {
            if let entry = storage[(startIndex + i) % capacity] {
                if let minLevel, entry.level < minLevel {
                    continue
                }
                ordered.append(entry)
            }
        }
        lock.unlock()
        return ordered
    }

    /// Removes all entries from memory.
    public func clear() {
        lock.lock()
        for i in 0..<capacity {
            storage[i] = nil
        }
        writeIndex = 0
        storedCount = 0
        lock.unlock()
    }

    /// Formats redacted in-memory entries as plain text (e.g. for copying diagnostics; never written to disk).
    public func formattedDump(minLevel: LogLevel? = nil) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return entries(minLevel: minLevel)
            .map { entry in
                "[\(formatter.string(from: entry.timestamp))] [\(entry.level.rawValue.uppercased())] [\(entry.category)] \(entry.message)"
            }
            .joined(separator: "\n")
    }
}
