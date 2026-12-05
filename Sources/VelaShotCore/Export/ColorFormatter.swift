import Foundation

/// Pure-Foundation color formatting and clipboard color-string parsing utilities.
public enum ColorFormatter {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Formats an `RGBA8Color` in the requested `ColorFormat`.
    public static func format(_ color: RGBA8Color, as format: ColorFormat) -> String {
        switch format {
        case .hex:
            if color.a < 255 {
                return String(
                    format: "#%02X%02X%02X%02X",
                    locale: posixLocale,
                    Int(color.r), Int(color.g), Int(color.b), Int(color.a)
                )
            }
            return String(
                format: "#%02X%02X%02X",
                locale: posixLocale,
                Int(color.r), Int(color.g), Int(color.b)
            )

        case .rgb:
            if color.a < 255 {
                let alpha = Double(color.a) / 255.0
                return String(
                    format: "rgba(%d, %d, %d, %.2f)",
                    locale: posixLocale,
                    Int(color.r), Int(color.g), Int(color.b), alpha
                )
            }
            return "rgb(\(color.r), \(color.g), \(color.b))"

        case .hsl:
            let hsl = rgbToHSL(color)
            if color.a < 255 {
                let alpha = Double(color.a) / 255.0
                return String(
                    format: "hsla(%d, %d%%, %d%%, %.2f)",
                    locale: posixLocale,
                    hsl.h, hsl.s, hsl.l, alpha
                )
            }
            return "hsl(\(hsl.h), \(hsl.s)%, \(hsl.l)%)"

        case .swiftUI:
            let rf = Double(color.r) / 255.0
            let gf = Double(color.g) / 255.0
            let bf = Double(color.b) / 255.0
            if color.a < 255 {
                let af = Double(color.a) / 255.0
                return String(
                    format: "Color(red: %.3f, green: %.3f, blue: %.3f, opacity: %.3f)",
                    locale: posixLocale,
                    rf, gf, bf, af
                )
            }
            return String(
                format: "Color(red: %.3f, green: %.3f, blue: %.3f)",
                locale: posixLocale,
                rf, gf, bf
            )
        }
    }

    /// Converts 8-bit sRGB channels to integer HSL components (`h: 0..<360`, `s: 0...100`, `l: 0...100`).
    public static func rgbToHSL(_ color: RGBA8Color) -> (h: Int, s: Int, l: Int) {
        let r = Double(color.r) / 255.0
        let g = Double(color.g) / 255.0
        let b = Double(color.b) / 255.0

        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC
        let lVal = (maxC + minC) * 0.5

        let sVal: Double
        var hVal: Double

        if delta <= 1e-12 {
            sVal = 0.0
            hVal = 0.0
        } else {
            let denom = 1.0 - abs(2.0 * lVal - 1.0)
            sVal = denom > 1e-12 ? (delta / denom) : 0.0
            if maxC == r {
                hVal = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == g {
                hVal = 60.0 * (((b - r) / delta) + 2.0)
            } else {
                hVal = 60.0 * (((r - g) / delta) + 4.0)
            }
            if hVal < 0 {
                hVal += 360.0
            }
        }

        let hInt = ((Int(hVal.rounded()) % 360) + 360) % 360
        let sInt = max(0, min(100, Int((sVal * 100.0).rounded())))
        let lInt = max(0, min(100, Int((lVal * 100.0).rounded())))
        return (h: hInt, s: sInt, l: lInt)
    }

    /// Parses `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, `rgb(r, g, b)`, or `rgba(r, g, b, a)` text into `RGBA8Color`.
    public static func parseColorString(_ text: String) -> RGBA8Color? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("#") {
            return parseHexColor(String(trimmed.dropFirst()))
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("rgba(") && lower.hasSuffix(")") {
            let inner = String(trimmed.dropFirst(5).dropLast())
            return parseRGBAComponents(inner, expectAlpha: true)
        }
        if lower.hasPrefix("rgb(") && lower.hasSuffix(")") {
            let inner = String(trimmed.dropFirst(4).dropLast())
            return parseRGBAComponents(inner, expectAlpha: false)
        }
        return nil
    }

    private static func parseHexColor(_ hex: String) -> RGBA8Color? {
        guard !hex.isEmpty,
              hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }

        let chars = Array(hex)
        switch chars.count {
        case 3:
            guard let r = hexNibble(chars[0]),
                  let g = hexNibble(chars[1]),
                  let b = hexNibble(chars[2]) else { return nil }
            return RGBA8Color(r: r * 17, g: g * 17, b: b * 17, a: 255)

        case 4:
            guard let r = hexNibble(chars[0]),
                  let g = hexNibble(chars[1]),
                  let b = hexNibble(chars[2]),
                  let a = hexNibble(chars[3]) else { return nil }
            return RGBA8Color(r: r * 17, g: g * 17, b: b * 17, a: a * 17)

        case 6:
            guard let r = hexByte(chars[0], chars[1]),
                  let g = hexByte(chars[2], chars[3]),
                  let b = hexByte(chars[4], chars[5]) else { return nil }
            return RGBA8Color(r: r, g: g, b: b, a: 255)

        case 8:
            guard let r = hexByte(chars[0], chars[1]),
                  let g = hexByte(chars[2], chars[3]),
                  let b = hexByte(chars[4], chars[5]),
                  let a = hexByte(chars[6], chars[7]) else { return nil }
            return RGBA8Color(r: r, g: g, b: b, a: a)

        default:
            return nil
        }
    }

    private static func parseRGBAComponents(_ inner: String, expectAlpha: Bool) -> RGBA8Color? {
        let parts = inner
            .split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        let expectedCount = expectAlpha ? 4 : 3
        guard parts.count == expectedCount else { return nil }

        guard let r = parseChannelByte(parts[0]),
              let g = parseChannelByte(parts[1]),
              let b = parseChannelByte(parts[2]) else {
            return nil
        }

        if !expectAlpha {
            return RGBA8Color(r: r, g: g, b: b, a: 255)
        }

        let alphaToken = parts[3]
        guard !alphaToken.isEmpty else { return nil }
        let alphaUnit: Double
        if alphaToken.hasSuffix("%") {
            let numStr = String(alphaToken.dropLast()).trimmingCharacters(in: .whitespaces)
            guard let pct = Double(numStr), pct.isFinite, pct >= 0.0, pct <= 100.0 else {
                return nil
            }
            alphaUnit = pct / 100.0
        } else {
            guard let val = Double(alphaToken), val.isFinite, val >= 0.0, val <= 1.0 else {
                return nil
            }
            alphaUnit = val
        }
        let a = UInt8(clamping: Int((alphaUnit * 255.0).rounded()))
        return RGBA8Color(r: r, g: g, b: b, a: a)
    }

    private static func parseChannelByte(_ token: String) -> UInt8? {
        guard !token.isEmpty,
              token.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(token),
              value >= 0, value <= 255 else {
            return nil
        }
        return UInt8(value)
    }

    private static func hexNibble(_ ch: Character) -> UInt8? {
        guard let v = UInt8(String(ch), radix: 16) else { return nil }
        return v
    }

    private static func hexByte(_ hi: Character, _ lo: Character) -> UInt8? {
        guard let h = hexNibble(hi), let l = hexNibble(lo) else { return nil }
        return (h << 4) | l
    }
}
