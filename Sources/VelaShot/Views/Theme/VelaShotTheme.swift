import AppKit
import Foundation
import SwiftUI
import VelaShotCore

// MARK: - Brand Asset Loader

private final class VelaShotAssetCache: @unchecked Sendable {
    static let shared = VelaShotAssetCache()

    private let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 16
        return cache
    }()

    func brandNSImage(named rawName: String) -> NSImage? {
        let baseName = rawName.hasSuffix(".png") ? String(rawName.dropLast(4)) : rawName
        let cacheKey = baseName as NSString
        if let cached = imageCache.object(forKey: cacheKey) {
            return cached
        }
        guard let url = velaShotResourceBundle.url(forResource: baseName, withExtension: "png")
                ?? Bundle.main.url(forResource: baseName, withExtension: "png"),
              let image = NSImage(contentsOf: url)
        else {
            return nil
        }
        imageCache.setObject(image, forKey: cacheKey)
        return image
    }
}

public func velaShotBrandNSImage(named name: String) -> NSImage? {
    VelaShotAssetCache.shared.brandNSImage(named: name)
}

public func velaShotBrandImage(_ name: String) -> Image {
    if let image = velaShotBrandNSImage(named: name) {
        return Image(nsImage: image)
    }
    return Image(systemName: "viewfinder")
}

/// Loads `VelaShotTray.png` as an 18×18 macOS template menu bar icon, falling back to `viewfinder`.
public func velaShotMenuBarIcon() -> NSImage {
    let base: NSImage
    if let cached = velaShotBrandNSImage(named: "VelaShotTray"),
       let copied = cached.copy() as? NSImage
    {
        base = copied
    } else if let symbol = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "VelaShot") {
        base = symbol
    } else {
        base = NSImage(size: NSSize(width: 18, height: 18))
    }
    base.size = NSSize(width: 18, height: 18)
    base.isTemplate = true
    return base
}

// MARK: - iOS 27 / macOS 27 Liquid Glass Design System (WCAG AA Light & Dark)

public struct VelaShotTheme: Equatable, Sendable {
    public let isDark: Bool

    public init(isDark: Bool) {
        self.isDark = isDark
    }

    public static let light = VelaShotTheme(isDark: false)
    public static let dark = VelaShotTheme(isDark: true)

    // Surfaces (Airy Glacial Neutral Light / Obsidian Graphite Glass Dark)
    public var canvas: Color { isDark ? Self.hex(0x111318) : Self.hex(0xF5F6FA) }
    public var sidebarSurface: Color { isDark ? Self.hex(0x161922) : Self.hex(0xEDF0F7) }
    public var panelSurface: Color { isDark ? Self.rgba(22, 26, 36, 0.84) : Self.rgba(255, 255, 255, 0.86) }
    public var surface: Color { isDark ? Self.rgba(30, 33, 44, 0.78) : Self.hex(0xFFFFFF) }
    public var surfaceSubtle: Color { isDark ? Self.rgba(42, 46, 60, 0.65) : Self.hex(0xEFF2F8) }
    public var selectedRow: Color { isDark ? Self.rgba(10, 132, 255, 0.22) : Self.rgba(0, 122, 255, 0.12) }
    public var heroBannerTop: Color { isDark ? Self.hex(0x171C28) : Self.hex(0xF7F9FF) }
    public var heroBannerBottom: Color { isDark ? Self.hex(0x121621) : Self.hex(0xEDF3FF) }

    // Ink (WCAG AA compliant contrast >= 4.6:1 on both light and dark surfaces)
    public var ink: Color { isDark ? Self.hex(0xF2F4F8) : Self.hex(0x1D1D1F) }
    public var inkStrong: Color { isDark ? Self.hex(0xFFFFFF) : Self.hex(0x0D0F14) }
    public var muted: Color { isDark ? Self.hex(0xA0A8B8) : Self.hex(0x585F6B) }
    public var subtle: Color { isDark ? Self.hex(0x8891A3) : Self.hex(0x68707D) }

    // Borders & Liquid Glass Optics
    public var line: Color { isDark ? Self.rgba(255, 255, 255, 0.10) : Self.rgba(15, 23, 42, 0.08) }
    public var panelBorder: Color { isDark ? Self.rgba(255, 255, 255, 0.16) : Self.rgba(15, 23, 42, 0.10) }
    public var glassRimTop: Color { isDark ? Self.rgba(255, 255, 255, 0.22) : Self.rgba(255, 255, 255, 0.75) }
    public var glassRimBottom: Color { isDark ? Self.rgba(255, 255, 255, 0.05) : Self.rgba(255, 255, 255, 0.12) }
    public var glassFill: Color { isDark ? Self.rgba(30, 33, 44, 0.66) : Self.rgba(255, 255, 255, 0.74) }
    public var glassShadow: Color { isDark ? Self.rgba(0, 0, 0, 0.36) : Self.rgba(15, 23, 42, 0.06) }

    // Accents (Apple Liquid Blue system; preserves property names for seamless compatibility)
    public var navy: Color { isDark ? Self.hex(0xE5ECFF) : Self.hex(0x1D1D1F) }
    public var deepNavy: Color { isDark ? Self.hex(0x0D1017) : Self.hex(0x111318) }
    /// Primary interactive Liquid Blue (`#0071E3` light >= 4.7:1 with white, `#0A84FF` dark).
    public var teal: Color { isDark ? Self.hex(0x0A84FF) : Self.hex(0x0071E3) }
    /// Luminous accent tint (`#007AFF` light / `#38BDF8` dark) for badges & highlights.
    public var tealBrand: Color { isDark ? Self.hex(0x38BDF8) : Self.hex(0x007AFF) }
    public var onAccent: Color { Self.hex(0xFFFFFF) }
    public var tealSoft: Color { isDark ? Self.rgba(10, 132, 255, 0.18) : Self.rgba(0, 122, 255, 0.11) }
    public var indigo: Color { isDark ? Self.hex(0x7B7FFF) : Self.hex(0x4F46E5) }
    public var indigoSoft: Color { isDark ? Self.rgba(99, 102, 241, 0.20) : Self.rgba(79, 70, 229, 0.11) }

    // Semantic States (WCAG AA >= 4.5:1)
    public var success: Color { isDark ? Self.hex(0x30D158) : Self.hex(0x1E7E34) }
    public var successSoft: Color { isDark ? Self.rgba(48, 209, 88, 0.18) : Self.rgba(30, 126, 52, 0.11) }
    public var warning: Color { isDark ? Self.hex(0xFF9F0A) : Self.hex(0xB25000) }
    public var warningSoft: Color { isDark ? Self.rgba(255, 159, 10, 0.18) : Self.rgba(178, 80, 0, 0.11) }
    public var danger: Color { isDark ? Self.hex(0xFF645A) : Self.hex(0xC81E1E) }
    public var dangerSoft: Color { isDark ? Self.rgba(255, 100, 90, 0.20) : Self.rgba(200, 30, 30, 0.10) }

    // Gradients
    public var heroBannerGradient: LinearGradient {
        LinearGradient(
            colors: [heroBannerTop, heroBannerBottom],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var accentGradient: LinearGradient {
        LinearGradient(
            colors: [Self.hex(0x1E90FF), Self.hex(0x0066E5)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public var heroLiquidBlueGradient: LinearGradient {
        LinearGradient(
            colors: [Self.hex(0x1C8EFF), Self.hex(0x0066E5)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var heroSkyIndigoGradient: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: Self.hex(0x38BDF8), location: 0.0),
                .init(color: Self.hex(0x247CFF), location: 0.46),
                .init(color: Self.hex(0x3B5BFF), location: 1.0)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var glassRimGradient: LinearGradient {
        LinearGradient(
            colors: [
                glassRimTop,
                isDark ? Self.rgba(255, 255, 255, 0.09) : Self.rgba(255, 255, 255, 0.28),
                glassRimBottom
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public var specularGlossBorder: LinearGradient {
        LinearGradient(
            colors: [
                Self.rgba(255, 255, 255, 0.35),
                Self.rgba(255, 255, 255, 0.09),
                Self.rgba(255, 255, 255, 0.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    public var accentGlowShadow: Color {
        Self.rgba(0, 113, 227, isDark ? 0.42 : 0.30)
    }

    public static func resolved(for mode: AppAppearanceMode, systemIsDark: Bool) -> VelaShotTheme {
        switch mode {
        case .dark: return .dark
        case .light: return .light
        case .system: return systemIsDark ? .dark : .light
        }
    }

    public static func preferredColorScheme(for mode: AppAppearanceMode) -> ColorScheme? {
        switch mode {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    private static func hex(_ value: UInt32, alpha: Double = 1.0) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
            opacity: alpha
        )
    }

    private static func rgba(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Color {
        Color(.sRGB, red: r / 255.0, green: g / 255.0, blue: b / 255.0, opacity: a)
    }
}

private struct VelaShotThemeKey: EnvironmentKey {
    static let defaultValue = VelaShotTheme.light
}

public extension EnvironmentValues {
    var velaShotTheme: VelaShotTheme {
        get { self[VelaShotThemeKey.self] }
        set { self[VelaShotThemeKey.self] = newValue }
    }
}

// MARK: - Reusable iOS 27 Liquid Glass Controls & Modifiers

public struct VelaPrimaryButtonStyle: ButtonStyle {
    public let theme: VelaShotTheme
    public let compact: Bool

    public init(theme: VelaShotTheme, compact: Bool = false) {
        self.theme = theme
        self.compact = compact
    }

    public func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, theme: theme, compact: compact)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let theme: VelaShotTheme
        let compact: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: compact ? 11.5 : 12.5, weight: .semibold))
                .foregroundStyle(theme.onAccent)
                .padding(.horizontal, compact ? 12 : 15)
                .frame(height: compact ? 26 : 30)
                .background(
                    Capsule(style: .continuous)
                        .fill(theme.accentGradient)
                        .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.86 : 1.0))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(isHovered && isEnabled && !configuration.isPressed ? 0.10 : 0.0))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(theme.specularGlossBorder, lineWidth: 1)
                )
                .shadow(
                    color: isEnabled ? theme.accentGlowShadow.opacity(isHovered ? 1.0 : 0.72) : .clear,
                    radius: isHovered ? 8 : 5,
                    x: 0,
                    y: isHovered ? 3 : 2
                )
                .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: isHovered)
                .onHover { isHovered = $0 }
        }
    }
}

public struct VelaSecondaryButtonStyle: ButtonStyle {
    public let theme: VelaShotTheme

    public init(theme: VelaShotTheme) {
        self.theme = theme
    }

    public func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, theme: theme)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let theme: VelaShotTheme
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isEnabled ? theme.inkStrong : theme.subtle)
                .padding(.horizontal, 13)
                .frame(height: 29)
                .background(
                    (isHovered && isEnabled ? theme.selectedRow : theme.glassFill)
                        .opacity(configuration.isPressed ? 0.78 : 1.0),
                    in: Capsule(style: .continuous)
                )
                .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(theme.glassRimGradient, lineWidth: 0.9)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(
                            isHovered && isEnabled ? theme.teal.opacity(0.32) : theme.panelBorder,
                            lineWidth: 0.75
                        )
                )
                .shadow(color: theme.glassShadow, radius: 4, x: 0, y: 1.5)
                .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.14), value: isHovered)
                .onHover { isHovered = $0 }
        }
    }
}

public struct VelaCardModifier: ViewModifier {
    public let theme: VelaShotTheme
    public let cornerRadius: CGFloat
    public let padding: CGFloat

    public init(theme: VelaShotTheme, cornerRadius: CGFloat = 14, padding: CGFloat = 15) {
        self.theme = theme
        self.cornerRadius = cornerRadius
        self.padding = padding
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                (theme.isDark ? theme.surface : theme.surface.opacity(0.80)),
                in: shape
            )
            .background(.ultraThinMaterial, in: shape)
            .overlay(
                shape
                    .strokeBorder(theme.glassRimGradient, lineWidth: 1.0)
            )
            .overlay(
                shape
                    .strokeBorder(theme.line, lineWidth: 0.6)
            )
            .shadow(
                color: theme.glassShadow,
                radius: theme.isDark ? 14 : 10,
                x: 0,
                y: theme.isDark ? 6 : 3
            )
    }
}

public extension View {
    func velaCard(theme: VelaShotTheme, cornerRadius: CGFloat = 14, padding: CGFloat = 15) -> some View {
        modifier(VelaCardModifier(theme: theme, cornerRadius: cornerRadius, padding: padding))
    }

    func liquidGlassCard(theme: VelaShotTheme, cornerRadius: CGFloat = 14, padding: CGFloat = 15) -> some View {
        modifier(VelaCardModifier(theme: theme, cornerRadius: cornerRadius, padding: padding))
    }
}

/// Deterministic single-pass horizontal wrapping `Layout` (zero `ViewThatFits`, zero preference cycles).
public struct FlowWrapLayout: Layout {
    public let horizontalSpacing: CGFloat
    public let verticalSpacing: CGFloat

    public init(horizontalSpacing: CGFloat = 8, verticalSpacing: CGFloat = 6) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let childProposal = ProposedViewSize(
            width: maxWidth.isFinite ? max(0, maxWidth) : nil,
            height: nil
        )

        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            if currentX > 0 && currentX + horizontalSpacing + size.width > maxWidth {
                currentY += rowHeight + verticalSpacing
                currentX = 0
                rowHeight = 0
            }
            if currentX > 0 {
                currentX += horizontalSpacing
            }
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
            maxUsedWidth = max(maxUsedWidth, currentX)
        }

        let totalWidth = maxWidth.isFinite ? min(maxWidth, maxUsedWidth) : maxUsedWidth
        return CGSize(width: totalWidth, height: currentY + rowHeight)
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let maxWidth = bounds.width
        let childProposal = ProposedViewSize(width: max(0, maxWidth), height: nil)

        struct RowItem {
            let subview: LayoutSubview
            let size: CGSize
        }

        var rows: [[RowItem]] = []
        var currentRow: [RowItem] = []
        var currentX: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            if !currentRow.isEmpty && currentX + horizontalSpacing + size.width > maxWidth {
                rows.append(currentRow)
                currentRow = []
                currentX = 0
            }
            if !currentRow.isEmpty {
                currentX += horizontalSpacing
            }
            currentRow.append(RowItem(subview: subview, size: size))
            currentX += size.width
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        var y = bounds.minY
        for row in rows {
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for item in row {
                let itemY = y + (rowHeight - item.size.height) * 0.5
                item.subview.place(
                    at: CGPoint(x: x, y: itemY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(
                        width: min(item.size.width, maxWidth),
                        height: item.size.height
                    )
                )
                x += item.size.width + horizontalSpacing
            }
            y += rowHeight + verticalSpacing
        }
    }
}
