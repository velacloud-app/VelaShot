import Foundation

/// Integer physical pixel dimensions.
public struct PixelSize: Codable, Equatable, Hashable, Sendable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public static let zero = PixelSize(width: 0, height: 0)
    public var isEmpty: Bool { width <= 0 || height <= 0 }
}

/// Complete physical export sizing plan covering optional Retina 1x downscaling and Backdrop expansion.
public struct ExportSizePlan: Codable, Equatable, Hashable, Sendable {
    public let sourcePixelSize: PixelSize
    /// Target screenshot content size in physical pixels (after optional Retina 1x downscale, before backdrop).
    public let contentPixelSize: PixelSize
    /// Final output image size in physical pixels (expanded by `2 * paddingPx` when backdrop is enabled).
    public let targetPixelSize: PixelSize
    public let paddingPx: Int
    public let contentOriginX: Int
    public let contentOriginY: Int
    public let outputScaleFactor: Double
    public let didDownscale: Bool

    public init(
        sourcePixelSize: PixelSize,
        contentPixelSize: PixelSize,
        targetPixelSize: PixelSize,
        paddingPx: Int,
        contentOriginX: Int,
        contentOriginY: Int,
        outputScaleFactor: Double,
        didDownscale: Bool
    ) {
        self.sourcePixelSize = sourcePixelSize
        self.contentPixelSize = contentPixelSize
        self.targetPixelSize = targetPixelSize
        self.paddingPx = max(0, paddingPx)
        self.contentOriginX = max(0, contentOriginX)
        self.contentOriginY = max(0, contentOriginY)
        self.outputScaleFactor = outputScaleFactor > 0 ? outputScaleFactor : 1.0
        self.didDownscale = didDownscale
    }

    /// Logical output dimensions in points (`targetPixelSize / outputScaleFactor`).
    public var logicalOutputSize: Size2D {
        Size2D(
            width: Double(targetPixelSize.width) / outputScaleFactor,
            height: Double(targetPixelSize.height) / outputScaleFactor
        )
    }
}

/// Pure-Foundation planner computing target pixel dimensions for Retina 1x downscale and Backdrop beautification.
public enum DownscalePlanner {
    /// Computes target physical pixel dimensions for a screenshot export without backdrop expansion.
    public static func plan(
        sourceWidthPx: Int,
        sourceHeightPx: Int,
        captureScale: Double,
        downscaleRetinaTo1x: Bool
    ) -> ExportSizePlan {
        let src = PixelSize(width: sourceWidthPx, height: sourceHeightPx)
        let safeScale = captureScale > 0 ? captureScale : 1.0

        guard !src.isEmpty else {
            return ExportSizePlan(
                sourcePixelSize: .zero,
                contentPixelSize: .zero,
                targetPixelSize: .zero,
                paddingPx: 0,
                contentOriginX: 0,
                contentOriginY: 0,
                outputScaleFactor: downscaleRetinaTo1x ? 1.0 : safeScale,
                didDownscale: false
            )
        }

        if downscaleRetinaTo1x && safeScale > 1.0 {
            let targetW = max(1, Int((Double(src.width) / safeScale).rounded()))
            let targetH = max(1, Int((Double(src.height) / safeScale).rounded()))
            let target = PixelSize(width: targetW, height: targetH)
            return ExportSizePlan(
                sourcePixelSize: src,
                contentPixelSize: target,
                targetPixelSize: target,
                paddingPx: 0,
                contentOriginX: 0,
                contentOriginY: 0,
                outputScaleFactor: 1.0,
                didDownscale: target != src
            )
        }

        return ExportSizePlan(
            sourcePixelSize: src,
            contentPixelSize: src,
            targetPixelSize: src,
            paddingPx: 0,
            contentOriginX: 0,
            contentOriginY: 0,
            outputScaleFactor: safeScale,
            didDownscale: false
        )
    }

    /// Computes target physical pixel dimensions including optional Backdrop padding expansion scaled to output DPI.
    public static func planWithBackdrop(
        sourceWidthPx: Int,
        sourceHeightPx: Int,
        captureScale: Double,
        downscaleRetinaTo1x: Bool,
        backdrop: BackdropStyle
    ) -> ExportSizePlan {
        let base = plan(
            sourceWidthPx: sourceWidthPx,
            sourceHeightPx: sourceHeightPx,
            captureScale: captureScale,
            downscaleRetinaTo1x: downscaleRetinaTo1x
        )

        guard backdrop.enabled, !base.contentPixelSize.isEmpty else {
            return base
        }

        let paddingPt = max(0.0, backdrop.padding)
        let paddingPx = max(0, Int((paddingPt * base.outputScaleFactor).rounded()))
        let expanded = PixelSize(
            width: base.contentPixelSize.width + paddingPx * 2,
            height: base.contentPixelSize.height + paddingPx * 2
        )

        return ExportSizePlan(
            sourcePixelSize: base.sourcePixelSize,
            contentPixelSize: base.contentPixelSize,
            targetPixelSize: expanded,
            paddingPx: paddingPx,
            contentOriginX: paddingPx,
            contentOriginY: paddingPx,
            outputScaleFactor: base.outputScaleFactor,
            didDownscale: base.didDownscale
        )
    }
}
