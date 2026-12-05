import Foundation

/// Resolves user-configurable screenshot filename templates with strict path-traversal and control-char sanitization.
public enum FileNameTemplate {
    public static let defaultFallbackBaseName = "VelaShot"
    public static let defaultFallbackAppName = "Screen"
    public static let maxBaseNameLength = 200
    public static let maxBaseUTF8Bytes = 200

    /// Resolves `{date}`, `{time}`, `{timestamp}`, `{w}`, `{h}`, `{app}` and appends `.\(format.fileExtension)`.
    public static func resolve(
        template: String,
        date: Date = Date(),
        timeZone: TimeZone = .current,
        width: Int,
        height: Int,
        appName: String? = nil,
        format: ImageExportFormat = .png
    ) -> String {
        let posix = Locale(identifier: "en_US_POSIX")

        let dateFormatter = DateFormatter()
        dateFormatter.locale = posix
        dateFormatter.timeZone = timeZone
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let dateString = dateFormatter.string(from: date)

        let timeFormatter = DateFormatter()
        timeFormatter.locale = posix
        timeFormatter.timeZone = timeZone
        timeFormatter.dateFormat = "HH-mm-ss"
        let timeString = timeFormatter.string(from: date)

        let timestampString = String(Int(date.timeIntervalSince1970))
        let wString = String(max(0, width))
        let hString = String(max(0, height))

        let rawApp = appName ?? ""
        let sanitizedApp = sanitizeComponent(rawApp)
        let appString = sanitizedApp.isEmpty ? defaultFallbackAppName : sanitizedApp

        var resolved = template.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolved.isEmpty {
            resolved = defaultFallbackBaseName
        }

        // Replace numeric/date tokens first, then `{app}` last so an app name containing `{w}` cannot expand.
        resolved = resolved
            .replacingOccurrences(of: "{date}", with: dateString)
            .replacingOccurrences(of: "{time}", with: timeString)
            .replacingOccurrences(of: "{timestamp}", with: timestampString)
            .replacingOccurrences(of: "{w}", with: wString)
            .replacingOccurrences(of: "{h}", with: hString)
            .replacingOccurrences(of: "{app}", with: appString)

        let ext = format.fileExtension
        let extSuffix = ".\(ext)"
        if resolved.lowercased().hasSuffix(extSuffix.lowercased()) {
            resolved = String(resolved.dropLast(extSuffix.count))
        }

        var safeBase = sanitizeComponent(resolved)
        if safeBase.isEmpty {
            safeBase = defaultFallbackBaseName
        }
        if safeBase.utf8.count > maxBaseUTF8Bytes {
            var truncated = String()
            truncated.reserveCapacity(maxBaseUTF8Bytes)
            var utf8ByteCount = 0
            for ch in safeBase {
                let charByteCount = ch.utf8.count
                if utf8ByteCount + charByteCount > maxBaseUTF8Bytes {
                    break
                }
                truncated.append(ch)
                utf8ByteCount += charByteCount
            }
            safeBase = sanitizeComponent(truncated)
            if safeBase.isEmpty {
                safeBase = defaultFallbackBaseName
            }
        }

        return "\(safeBase).\(ext)"
    }

    /// Sanitizes an arbitrary string into a safe single macOS filename component:
    /// strips control characters, replaces path separators (`/`, `\`, `:`) and unsafe characters,
    /// neutralizes `..` traversal sequences, and strips leading/trailing dots and whitespace.
    public static func sanitizeComponent(_ raw: String) -> String {
        let forbiddenScalars: Set<UnicodeScalar> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var out = String()
        out.reserveCapacity(raw.count)

        for scalar in raw.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) {
                continue
            }
            if forbiddenScalars.contains(scalar) {
                out.append("_")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }

        while out.contains("..") {
            out = out.replacingOccurrences(of: "..", with: "_")
        }

        var previousCount = -1
        while out.count != previousCount {
            previousCount = out.count
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
            while out.hasPrefix(".") {
                out.removeFirst()
            }
            while out.hasSuffix(".") {
                out.removeLast()
            }
        }
        return out
    }
}
