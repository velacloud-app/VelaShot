import Foundation

/// Supported `velashot://` deep-link routes for VelaSpot, VelaTap, and Apple Shortcuts integration.
public enum VelaShotRoute: Equatable, Hashable, Sendable {
    case captureArea(delaySeconds: Int?)
    case captureScroll
    case captureOCR
    case pinClipboard
    case openSettings
    case disableMouseThrough
}

/// Parses and validates `velashot://` URLs case-insensitively while rejecting foreign schemes and unknown paths.
public enum URLRouteParser {
    public static let scheme = "velashot"
    public static let maxDelaySeconds = 15

    public static func parse(_ urlString: String) -> VelaShotRoute? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return parse(url)
    }

    public static func parse(_ url: URL) -> VelaShotRoute? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == scheme else {
            return nil
        }

        let host = (components.host ?? "").lowercased()
        let pathParts = components.path
            .split(separator: "/")
            .map { $0.lowercased() }

        switch (host, pathParts) {
        case ("capture", ["area"]):
            let delay = parseDelaySeconds(from: components.queryItems)
            return .captureArea(delaySeconds: delay)

        case ("capture", ["scroll"]):
            return .captureScroll

        case ("capture", ["ocr"]):
            return .captureOCR

        case ("pin", ["clipboard"]):
            return .pinClipboard

        case ("pin", ["unthrough"]):
            return .disableMouseThrough

        case ("settings", []):
            return .openSettings

        default:
            return nil
        }
    }

    private static func parseDelaySeconds(from queryItems: [URLQueryItem]?) -> Int? {
        guard let items = queryItems else { return nil }
        guard let item = items.first(where: { $0.name.lowercased() == "delay" }),
              let rawValue = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = Int(rawValue),
              seconds >= 0 else {
            return nil
        }
        return min(maxDelaySeconds, seconds)
    }
}
