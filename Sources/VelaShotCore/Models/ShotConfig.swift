import Foundation

/// Carbon global hotkey descriptor (matching VelaSpot/VelaTap conventions).
public struct HotkeyConfig: Codable, Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32
    public var displayLabel: String

    public init(keyCode: UInt32, modifiers: UInt32, displayLabel: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.displayLabel = displayLabel
    }

    // Carbon modifier masks: cmdKey = 256, shiftKey = 512, optionKey = 2048, controlKey = 4096
    public static let cmdMask: UInt32 = 256
    public static let shiftMask: UInt32 = 512
    public static let optionMask: UInt32 = 2048
    public static let controlMask: UInt32 = 4096

    // Option-family defaults (locked design decision #2: zero conflict with VelaSpot ⌥Space & macOS defaults)
    public static let defaultAreaCapture = HotkeyConfig(keyCode: 0, modifiers: optionMask, displayLabel: "⌥A")
    public static let defaultPin = HotkeyConfig(keyCode: 1, modifiers: optionMask, displayLabel: "⌥S")
    public static let defaultScrollCapture = HotkeyConfig(keyCode: 37, modifiers: optionMask, displayLabel: "⌥L")
    public static let defaultOCR = HotkeyConfig(keyCode: 31, modifiers: optionMask, displayLabel: "⌥O")
    public static let defaultToggleMouseThrough = HotkeyConfig(keyCode: 7, modifiers: shiftMask | optionMask, displayLabel: "⇧⌥X")

    // Snipaste classic F-key preset
    public static let snipasteAreaCapture = HotkeyConfig(keyCode: 122, modifiers: 0, displayLabel: "F1")
    public static let snipastePin = HotkeyConfig(keyCode: 99, modifiers: 0, displayLabel: "F3")
    public static let snipasteScrollCapture = HotkeyConfig(keyCode: 122, modifiers: shiftMask, displayLabel: "⇧F1")
    public static let snipasteOCR = HotkeyConfig(keyCode: 122, modifiers: optionMask, displayLabel: "⌥F1")
    public static let snipasteToggleMouseThrough = HotkeyConfig(keyCode: 118, modifiers: shiftMask, displayLabel: "⇧F4")
}

/// Named hotkey presets exposed in Settings.
public enum HotkeyPreset: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case optionFamily
    case snipasteClassic
}

/// Export image format options.
public enum ImageExportFormat: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case png
    case jpeg
    case tiff

    public var fileExtension: String {
        switch self {
        case .png: return "png"
        case .jpeg: return "jpg"
        case .tiff: return "tiff"
        }
    }
}

/// Action performed on double-clicking a floating Pin window.
public enum PinDoubleClickAction: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case closeOrHide
    case foldThumbnail
}

/// Single-window capture visual mode.
public enum WindowCaptureStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case independentRoundedNoShadow
    case flatCrop
    case roundedWithShadow
}

/// Appearance mode preference.
public enum AppAppearanceMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case system
    case light
    case dark
}

/// Scrolling capture algorithm and safety guardrail settings.
public struct ScrollCaptureConfig: Codable, Equatable, Hashable, Sendable {
    public var maxHeightPixels: Int
    public var maxFrames: Int
    public var maxMemoryBytes: Int
    public var autoScrollStepPixels: Int
    public var autoScrollIntervalMs: Int
    public var bottomOutConsecutiveFrames: Int
    public var excludeStickyHeadersAndFooters: Bool

    public init(
        maxHeightPixels: Int = 30_000,
        maxFrames: Int = 300,
        maxMemoryBytes: Int = 300 * 1024 * 1024,
        autoScrollStepPixels: Int = 180,
        autoScrollIntervalMs: Int = 140,
        bottomOutConsecutiveFrames: Int = 3,
        excludeStickyHeadersAndFooters: Bool = true
    ) {
        self.maxHeightPixels = max(2_000, min(60_000, maxHeightPixels))
        self.maxFrames = max(10, min(1_000, maxFrames))
        self.maxMemoryBytes = max(32 * 1024 * 1024, min(600 * 1024 * 1024, maxMemoryBytes))
        self.autoScrollStepPixels = max(40, min(600, autoScrollStepPixels))
        self.autoScrollIntervalMs = max(60, min(500, autoScrollIntervalMs))
        self.bottomOutConsecutiveFrames = max(2, min(10, bottomOutConsecutiveFrames))
        self.excludeStickyHeadersAndFooters = excludeStickyHeadersAndFooters
    }

    private enum CodingKeys: String, CodingKey {
        case maxHeightPixels
        case maxFrames
        case maxMemoryBytes
        case autoScrollStepPixels
        case autoScrollIntervalMs
        case bottomOutConsecutiveFrames
        case excludeStickyHeadersAndFooters
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ScrollCaptureConfig()
        self.init(
            maxHeightPixels: try container.decodeIfPresent(Int.self, forKey: .maxHeightPixels) ?? defaults.maxHeightPixels,
            maxFrames: try container.decodeIfPresent(Int.self, forKey: .maxFrames) ?? defaults.maxFrames,
            maxMemoryBytes: try container.decodeIfPresent(Int.self, forKey: .maxMemoryBytes) ?? defaults.maxMemoryBytes,
            autoScrollStepPixels: try container.decodeIfPresent(Int.self, forKey: .autoScrollStepPixels) ?? defaults.autoScrollStepPixels,
            autoScrollIntervalMs: try container.decodeIfPresent(Int.self, forKey: .autoScrollIntervalMs) ?? defaults.autoScrollIntervalMs,
            bottomOutConsecutiveFrames: try container.decodeIfPresent(Int.self, forKey: .bottomOutConsecutiveFrames) ?? defaults.bottomOutConsecutiveFrames,
            excludeStickyHeadersAndFooters: try container.decodeIfPresent(Bool.self, forKey: .excludeStickyHeadersAndFooters) ?? defaults.excludeStickyHeadersAndFooters
        )
    }
}

/// Persistent application configuration for VelaShot.
public struct ShotConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var areaCaptureHotkey: HotkeyConfig
    public var pinHotkey: HotkeyConfig
    public var scrollCaptureHotkey: HotkeyConfig
    public var ocrHotkey: HotkeyConfig
    public var toggleMouseThroughHotkey: HotkeyConfig

    public var windowCaptureStyle: WindowCaptureStyle
    public var includeCursorInCapture: Bool
    public var delaySeconds: Int
    public var defaultColorFormat: ColorFormat

    public var exportFormat: ImageExportFormat
    public var jpegQuality: Double
    public var downscaleRetinaTo1x: Bool
    public var autoArchiveEnabled: Bool
    public var autoArchiveDirectory: String
    public var fileNameTemplate: String

    public var pinDoubleClickAction: PinDoubleClickAction
    public var pinFollowAllSpacesByDefault: Bool
    public var pinDefaultOpacity: Double

    public var scrollConfig: ScrollCaptureConfig
    public var backdropDefault: BackdropStyle

    public var launchAtLogin: Bool
    public var autoCheckForUpdates: Bool
    public var appearanceMode: AppAppearanceMode
    public var languageOverride: String?
    public var historyLimit: Int
    public var historyMemoryBudgetBytes: Int

    public init(
        schemaVersion: Int = ShotConfig.currentSchemaVersion,
        areaCaptureHotkey: HotkeyConfig = .defaultAreaCapture,
        pinHotkey: HotkeyConfig = .defaultPin,
        scrollCaptureHotkey: HotkeyConfig = .defaultScrollCapture,
        ocrHotkey: HotkeyConfig = .defaultOCR,
        toggleMouseThroughHotkey: HotkeyConfig = .defaultToggleMouseThrough,
        windowCaptureStyle: WindowCaptureStyle = .independentRoundedNoShadow,
        includeCursorInCapture: Bool = false,
        delaySeconds: Int = 0,
        defaultColorFormat: ColorFormat = .hex,
        exportFormat: ImageExportFormat = .png,
        jpegQuality: Double = 0.92,
        downscaleRetinaTo1x: Bool = false,
        autoArchiveEnabled: Bool = false,
        autoArchiveDirectory: String = "~/Pictures/VelaShot",
        fileNameTemplate: String = "VelaShot_{date}_{time}_{w}x{h}",
        pinDoubleClickAction: PinDoubleClickAction = .closeOrHide,
        pinFollowAllSpacesByDefault: Bool = true,
        pinDefaultOpacity: Double = 1.0,
        scrollConfig: ScrollCaptureConfig = ScrollCaptureConfig(),
        backdropDefault: BackdropStyle = BackdropStyle(),
        launchAtLogin: Bool = false,
        autoCheckForUpdates: Bool = true,
        appearanceMode: AppAppearanceMode = .system,
        languageOverride: String? = nil,
        historyLimit: Int = 15,
        historyMemoryBudgetBytes: Int = 128 * 1024 * 1024
    ) {
        self.schemaVersion = schemaVersion
        self.areaCaptureHotkey = areaCaptureHotkey
        self.pinHotkey = pinHotkey
        self.scrollCaptureHotkey = scrollCaptureHotkey
        self.ocrHotkey = ocrHotkey
        self.toggleMouseThroughHotkey = toggleMouseThroughHotkey
        self.windowCaptureStyle = windowCaptureStyle
        self.includeCursorInCapture = includeCursorInCapture
        self.delaySeconds = max(0, min(15, delaySeconds))
        self.defaultColorFormat = defaultColorFormat
        self.exportFormat = exportFormat
        let safeJpegQuality = jpegQuality.isFinite ? jpegQuality : 0.92
        self.jpegQuality = min(1.0, max(0.3, safeJpegQuality))
        self.downscaleRetinaTo1x = downscaleRetinaTo1x
        self.autoArchiveEnabled = autoArchiveEnabled
        self.autoArchiveDirectory = autoArchiveDirectory
        self.fileNameTemplate = fileNameTemplate
        self.pinDoubleClickAction = pinDoubleClickAction
        self.pinFollowAllSpacesByDefault = pinFollowAllSpacesByDefault
        let safePinOpacity = pinDefaultOpacity.isFinite ? pinDefaultOpacity : 1.0
        self.pinDefaultOpacity = min(1.0, max(0.15, safePinOpacity))
        self.scrollConfig = scrollConfig
        self.backdropDefault = backdropDefault
        self.launchAtLogin = launchAtLogin
        self.autoCheckForUpdates = autoCheckForUpdates
        self.appearanceMode = appearanceMode
        self.languageOverride = languageOverride
        self.historyLimit = max(1, min(30, historyLimit))
        self.historyMemoryBudgetBytes = max(16 * 1024 * 1024, min(256 * 1024 * 1024, historyMemoryBudgetBytes))
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case areaCaptureHotkey
        case pinHotkey
        case scrollCaptureHotkey
        case ocrHotkey
        case toggleMouseThroughHotkey
        case windowCaptureStyle
        case includeCursorInCapture
        case delaySeconds
        case defaultColorFormat
        case exportFormat
        case jpegQuality
        case downscaleRetinaTo1x
        case autoArchiveEnabled
        case autoArchiveDirectory
        case fileNameTemplate
        case pinDoubleClickAction
        case pinFollowAllSpacesByDefault
        case pinDefaultOpacity
        case scrollConfig
        case backdropDefault
        case launchAtLogin
        case autoCheckForUpdates
        case appearanceMode
        case languageOverride
        case historyLimit
        case historyMemoryBudgetBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ShotConfig()
        self.init(
            schemaVersion: try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? defaults.schemaVersion,
            areaCaptureHotkey: try container.decodeIfPresent(HotkeyConfig.self, forKey: .areaCaptureHotkey) ?? defaults.areaCaptureHotkey,
            pinHotkey: try container.decodeIfPresent(HotkeyConfig.self, forKey: .pinHotkey) ?? defaults.pinHotkey,
            scrollCaptureHotkey: try container.decodeIfPresent(HotkeyConfig.self, forKey: .scrollCaptureHotkey) ?? defaults.scrollCaptureHotkey,
            ocrHotkey: try container.decodeIfPresent(HotkeyConfig.self, forKey: .ocrHotkey) ?? defaults.ocrHotkey,
            toggleMouseThroughHotkey: try container.decodeIfPresent(HotkeyConfig.self, forKey: .toggleMouseThroughHotkey) ?? defaults.toggleMouseThroughHotkey,
            windowCaptureStyle: try container.decodeIfPresent(WindowCaptureStyle.self, forKey: .windowCaptureStyle) ?? defaults.windowCaptureStyle,
            includeCursorInCapture: try container.decodeIfPresent(Bool.self, forKey: .includeCursorInCapture) ?? defaults.includeCursorInCapture,
            delaySeconds: try container.decodeIfPresent(Int.self, forKey: .delaySeconds) ?? defaults.delaySeconds,
            defaultColorFormat: try container.decodeIfPresent(ColorFormat.self, forKey: .defaultColorFormat) ?? defaults.defaultColorFormat,
            exportFormat: try container.decodeIfPresent(ImageExportFormat.self, forKey: .exportFormat) ?? defaults.exportFormat,
            jpegQuality: try container.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? defaults.jpegQuality,
            downscaleRetinaTo1x: try container.decodeIfPresent(Bool.self, forKey: .downscaleRetinaTo1x) ?? defaults.downscaleRetinaTo1x,
            autoArchiveEnabled: try container.decodeIfPresent(Bool.self, forKey: .autoArchiveEnabled) ?? defaults.autoArchiveEnabled,
            autoArchiveDirectory: try container.decodeIfPresent(String.self, forKey: .autoArchiveDirectory) ?? defaults.autoArchiveDirectory,
            fileNameTemplate: try container.decodeIfPresent(String.self, forKey: .fileNameTemplate) ?? defaults.fileNameTemplate,
            pinDoubleClickAction: try container.decodeIfPresent(PinDoubleClickAction.self, forKey: .pinDoubleClickAction) ?? defaults.pinDoubleClickAction,
            pinFollowAllSpacesByDefault: try container.decodeIfPresent(Bool.self, forKey: .pinFollowAllSpacesByDefault) ?? defaults.pinFollowAllSpacesByDefault,
            pinDefaultOpacity: try container.decodeIfPresent(Double.self, forKey: .pinDefaultOpacity) ?? defaults.pinDefaultOpacity,
            scrollConfig: try container.decodeIfPresent(ScrollCaptureConfig.self, forKey: .scrollConfig) ?? defaults.scrollConfig,
            backdropDefault: try container.decodeIfPresent(BackdropStyle.self, forKey: .backdropDefault) ?? defaults.backdropDefault,
            launchAtLogin: try container.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin,
            autoCheckForUpdates: try container.decodeIfPresent(Bool.self, forKey: .autoCheckForUpdates) ?? defaults.autoCheckForUpdates,
            appearanceMode: try container.decodeIfPresent(AppAppearanceMode.self, forKey: .appearanceMode) ?? defaults.appearanceMode,
            languageOverride: try container.decodeIfPresent(String.self, forKey: .languageOverride) ?? defaults.languageOverride,
            historyLimit: try container.decodeIfPresent(Int.self, forKey: .historyLimit) ?? defaults.historyLimit,
            historyMemoryBudgetBytes: try container.decodeIfPresent(Int.self, forKey: .historyMemoryBudgetBytes) ?? defaults.historyMemoryBudgetBytes
        )
    }

    public mutating func applyHotkeyPreset(_ preset: HotkeyPreset) {
        switch preset {
        case .optionFamily:
            areaCaptureHotkey = .defaultAreaCapture
            pinHotkey = .defaultPin
            scrollCaptureHotkey = .defaultScrollCapture
            ocrHotkey = .defaultOCR
            toggleMouseThroughHotkey = .defaultToggleMouseThrough
        case .snipasteClassic:
            areaCaptureHotkey = .snipasteAreaCapture
            pinHotkey = .snipastePin
            scrollCaptureHotkey = .snipasteScrollCapture
            ocrHotkey = .snipasteOCR
            toggleMouseThroughHotkey = .snipasteToggleMouseThrough
        }
    }
}
