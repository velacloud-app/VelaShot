import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import VelaShotCore

/// Compact 160×188 GPU-composited Snipaste-style 15×11 pixel loupe card.
///
/// Architecture:
/// - The 15×11 magnified loupe samples the ALREADY-UPLOADED full-screen `displayImage` directly on the GPU
///   via `CALayer.contentsRect` + `.nearest` filtering — ZERO CPU pixel crops, ZERO `CGImage` allocations,
///   and ZERO `CGContext` blits per mouse move at 120Hz!
/// - Static pixel grid lines, translucent crosshair bands, and double-contrast center pixel reticle are
///   pre-built once into `CAShapeLayer`s at initialization and never redrawn during pointer tracking.
/// - Only the compact `160×73` footer redraws its 3 text lines & color swatch when values actually change.
@MainActor
internal final class OverlayMagnifierView: NSView {
    static let patchCols: Int = 15
    static let patchRows: Int = 11
    static let cardSize = NSSize(width: 160, height: 188)

    private static let halfCols: Int = patchCols / 2
    private static let halfRows: Int = patchRows / 2
    private static let gridWidth: CGFloat = 150
    private static let gridHeight: CGFloat = 110
    private static let gridOriginX: CGFloat = (cardSize.width - gridWidth) * 0.5
    private static let gridOriginY: CGFloat = 5
    private static let cellSize: CGFloat = 10.0

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "contentsRect": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "path": NSNull(),
        "backgroundColor": NSNull(),
        "borderColor": NSNull(),
        "borderWidth": NSNull()
    ]

    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let cardBGColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [18.0 / 255.0, 20.0 / 255.0, 26.0 / 255.0, 0.90])
        ?? CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 0.90)
    private static let padBGColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [0.08, 0.08, 0.10, 1.0])
        ?? CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
    private static let gridLineColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 0.12])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.12)
    private static let axisBandFillColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, 0.22])
        ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 0.22)
    private static let axisRailStrokeColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [90.0 / 255.0, 200.0 / 255.0, 250.0 / 255.0, 0.62])
        ?? CGColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 0.62)
    private static let outerGraphiteColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [0x0D / 255.0, 0x0F / 255.0, 0x14 / 255.0, 0.96])
        ?? CGColor(red: 0.05, green: 0.06, blue: 0.08, alpha: 0.96)
    private static let innerWhiteColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1, 1, 1, 0.98])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.98)
    private static let gridBezelColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1, 1, 1, 0.18])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.18)
    private static let cardRimColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1, 1, 1, 0.22])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.22)

    private static let localGridPath: CGPath = {
        let path = CGMutablePath()
        for col in 1..<patchCols {
            let x = CGFloat(col) * cellSize
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: gridHeight))
        }
        for row in 1..<patchRows {
            let y = CGFloat(row) * cellSize
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: gridWidth, y: y))
        }
        return path
    }()

    private static let localAxisBandPath: CGPath = {
        let centerColX = CGFloat(halfCols) * cellSize
        let centerRowY = CGFloat(halfRows) * cellSize
        let centerRect = CGRect(x: centerColX, y: centerRowY, width: cellSize, height: cellSize)
        let path = CGMutablePath()
        path.addRect(CGRect(x: 0, y: centerRowY, width: centerColX, height: cellSize))
        path.addRect(CGRect(x: centerRect.maxX, y: centerRowY, width: gridWidth - centerRect.maxX, height: cellSize))
        path.addRect(CGRect(x: centerColX, y: 0, width: cellSize, height: centerRowY))
        path.addRect(CGRect(x: centerColX, y: centerRect.maxY, width: cellSize, height: gridHeight - centerRect.maxY))
        return path
    }()

    private static let localAxisRailPath: CGPath = {
        let centerColX = CGFloat(halfCols) * cellSize
        let centerRowY = CGFloat(halfRows) * cellSize
        let path = CGMutablePath()
        path.addRect(CGRect(x: 0, y: centerRowY, width: gridWidth, height: cellSize))
        path.addRect(CGRect(x: centerColX, y: 0, width: cellSize, height: gridHeight))
        return path
    }()

    private static let localReticleOuterPath: CGPath = {
        let centerRect = CGRect(
            x: CGFloat(halfCols) * cellSize,
            y: CGFloat(halfRows) * cellSize,
            width: cellSize,
            height: cellSize
        )
        return CGPath(rect: centerRect.insetBy(dx: -0.4, dy: -0.4), transform: nil)
    }()

    private static let localReticleInnerPath: CGPath = {
        let centerRect = CGRect(
            x: CGFloat(halfCols) * cellSize,
            y: CGFloat(halfRows) * cellSize,
            width: cellSize,
            height: cellSize
        )
        return CGPath(rect: centerRect.insetBy(dx: 0.45, dy: 0.45), transform: nil)
    }()

    // GPU layer hierarchy
    private let cardBackgroundLayer = CALayer()
    private let loupeClipLayer = CALayer()
    private let loupeImageLayer = CALayer()
    private let gridLinesLayer = CAShapeLayer()
    private let axisBandFillLayer = CAShapeLayer()
    private let axisRailStrokeLayer = CAShapeLayer()
    private let reticleOuterLayer = CAShapeLayer()
    private let reticleInnerLayer = CAShapeLayer()
    private let footerView: OverlayMagnifierFooterView

    private var currentDisplayImageID: ObjectIdentifier?
    private var lastLoupePixel: (x: Int, y: Int)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(languageOverride: String?) {
        let rect = NSRect(origin: .zero, size: Self.cardSize)
        let footerY = Self.gridOriginY + Self.gridHeight
        self.footerView = OverlayMagnifierFooterView(
            frame: NSRect(x: 0, y: footerY, width: Self.cardSize.width, height: Self.cardSize.height - footerY),
            languageOverride: languageOverride
        )
        super.init(frame: rect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerRadius = 12
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.42
        layer?.shadowRadius = 12
        layer?.shadowOffset = CGSize(width: 0, height: -4)
        layer?.shadowPath = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)

        setupLayers(cardRect: rect)
        addSubview(footerView)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLayerContentsScale()
    }

    func reconfigure(languageOverride: String?) {
        releaseResources()
        footerView.setLanguageOverride(languageOverride)
    }

    func update(
        displayImage: CGImage?,
        pixelCoord: (x: Int, y: Int),
        activeDragPixelSize: (w: Int, h: Int)?,
        centerColor: RGBA8Color,
        colorFormat: ColorFormat,
        languageOverride: String?
    ) {
        let nextImageID = displayImage.map(ObjectIdentifier.init)
        let imageChanged = (nextImageID != currentDisplayImageID)

        if let img = displayImage, img.width > 0, img.height > 0 {
            let cx = max(0, min(img.width - 1, pixelCoord.x))
            let cy = max(0, min(img.height - 1, pixelCoord.y))
            let pixelChanged = (lastLoupePixel?.x != cx || lastLoupePixel?.y != cy)

            if imageChanged || pixelChanged {
                CATransaction.begin()
                CATransaction.setDisableActions(true)

                if imageChanged {
                    currentDisplayImageID = nextImageID
                    loupeImageLayer.contents = img
                }

                lastLoupePixel = (cx, cy)

                let imgW = img.width
                let imgH = img.height
                let srcStartX = cx - Self.halfCols
                let srcStartY = cy - Self.halfRows

                let cropX = max(0, srcStartX)
                let cropY = max(0, srcStartY)
                let cropMaxX = min(imgW, srcStartX + Self.patchCols)
                let cropMaxY = min(imgH, srcStartY + Self.patchRows)
                let cropW = cropMaxX - cropX
                let cropH = cropMaxY - cropY

                if cropW > 0 && cropH > 0 {
                    let dstColOffset = cropX - srcStartX
                    let dstRowOffset = cropY - srcStartY
                    let nextFrame = CGRect(
                        x: CGFloat(dstColOffset) * Self.cellSize,
                        y: CGFloat(dstRowOffset) * Self.cellSize,
                        width: CGFloat(cropW) * Self.cellSize,
                        height: CGFloat(cropH) * Self.cellSize
                    )
                    if loupeImageLayer.frame != nextFrame {
                        loupeImageLayer.frame = nextFrame
                    }

                    // Under our flipped NSView (`isFlipped = true`), `loupeImageLayer` inherits flipped
                    // geometry (`contentsAreFlipped() == true`), where `contentsRect` origin (0, 0) is the
                    // top-left pixel of the CGImage. The fallback handles non-flipped layer contexts cleanly.
                    let normX = CGFloat(cropX) / CGFloat(imgW)
                    let normW = CGFloat(cropW) / CGFloat(imgW)
                    let normH = CGFloat(cropH) / CGFloat(imgH)
                    let normY: CGFloat = loupeImageLayer.contentsAreFlipped()
                        ? (CGFloat(cropY) / CGFloat(imgH))
                        : (1.0 - CGFloat(cropY + cropH) / CGFloat(imgH))

                    loupeImageLayer.contentsRect = CGRect(x: normX, y: normY, width: normW, height: normH)
                    if loupeImageLayer.isHidden {
                        loupeImageLayer.isHidden = false
                    }
                } else {
                    loupeImageLayer.isHidden = true
                }

                CATransaction.commit()
            }
        } else if imageChanged || !loupeImageLayer.isHidden {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            loupeImageLayer.contents = nil
            loupeImageLayer.isHidden = true
            CATransaction.commit()
            currentDisplayImageID = nil
            lastLoupePixel = nil
        }

        footerView.update(
            pixelCoord: pixelCoord,
            activeDragPixelSize: activeDragPixelSize,
            centerColor: centerColor,
            colorFormat: colorFormat,
            languageOverride: languageOverride
        )
    }

    /// Immediately drops the retained full-screen `CGImage` reference from the GPU layer on overlay dismiss.
    func releaseResources() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        loupeImageLayer.contents = nil
        loupeImageLayer.isHidden = true
        CATransaction.commit()
        currentDisplayImageID = nil
        lastLoupePixel = nil
        isHidden = true
        footerView.reset()
    }

    // MARK: - Private Layer Construction

    private func setupLayers(cardRect: CGRect) {
        guard let rootLayer = layer else { return }
        let gridRect = CGRect(x: Self.gridOriginX, y: Self.gridOriginY, width: Self.gridWidth, height: Self.gridHeight)
        let gridBounds = CGRect(origin: .zero, size: gridRect.size)

        cardBackgroundLayer.frame = cardRect
        cardBackgroundLayer.backgroundColor = Self.cardBGColor
        cardBackgroundLayer.cornerRadius = 12
        cardBackgroundLayer.borderWidth = 1.0
        cardBackgroundLayer.borderColor = Self.cardRimColor
        cardBackgroundLayer.masksToBounds = true
        cardBackgroundLayer.actions = Self.disabledActions

        loupeClipLayer.frame = gridRect
        loupeClipLayer.cornerRadius = 7.5
        loupeClipLayer.masksToBounds = true
        loupeClipLayer.backgroundColor = Self.padBGColor
        loupeClipLayer.borderWidth = 0.75
        loupeClipLayer.borderColor = Self.gridBezelColor
        loupeClipLayer.actions = Self.disabledActions

        loupeImageLayer.frame = gridBounds
        loupeImageLayer.contentsGravity = .resize
        loupeImageLayer.magnificationFilter = .nearest
        loupeImageLayer.minificationFilter = .nearest
        loupeImageLayer.isHidden = true
        loupeImageLayer.actions = Self.disabledActions

        gridLinesLayer.frame = gridBounds
        gridLinesLayer.path = Self.localGridPath
        gridLinesLayer.fillColor = nil
        gridLinesLayer.strokeColor = Self.gridLineColor
        gridLinesLayer.lineWidth = 0.5
        gridLinesLayer.actions = Self.disabledActions

        axisBandFillLayer.frame = gridBounds
        axisBandFillLayer.path = Self.localAxisBandPath
        axisBandFillLayer.fillColor = Self.axisBandFillColor
        axisBandFillLayer.strokeColor = nil
        axisBandFillLayer.actions = Self.disabledActions

        axisRailStrokeLayer.frame = gridBounds
        axisRailStrokeLayer.path = Self.localAxisRailPath
        axisRailStrokeLayer.fillColor = nil
        axisRailStrokeLayer.strokeColor = Self.axisRailStrokeColor
        axisRailStrokeLayer.lineWidth = 0.6
        axisRailStrokeLayer.actions = Self.disabledActions

        reticleOuterLayer.frame = gridBounds
        reticleOuterLayer.path = Self.localReticleOuterPath
        reticleOuterLayer.fillColor = nil
        reticleOuterLayer.strokeColor = Self.outerGraphiteColor
        reticleOuterLayer.lineWidth = 2.4
        reticleOuterLayer.actions = Self.disabledActions

        reticleInnerLayer.frame = gridBounds
        reticleInnerLayer.path = Self.localReticleInnerPath
        reticleInnerLayer.fillColor = nil
        reticleInnerLayer.strokeColor = Self.innerWhiteColor
        reticleInnerLayer.lineWidth = 1.25
        reticleInnerLayer.actions = Self.disabledActions

        loupeClipLayer.addSublayer(loupeImageLayer)
        loupeClipLayer.addSublayer(gridLinesLayer)
        loupeClipLayer.addSublayer(axisBandFillLayer)
        loupeClipLayer.addSublayer(axisRailStrokeLayer)
        loupeClipLayer.addSublayer(reticleOuterLayer)
        loupeClipLayer.addSublayer(reticleInnerLayer)

        rootLayer.addSublayer(cardBackgroundLayer)
        rootLayer.addSublayer(loupeClipLayer)
        updateLayerContentsScale()
    }

    private func updateLayerContentsScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardBackgroundLayer.contentsScale = scale
        loupeClipLayer.contentsScale = scale
        gridLinesLayer.contentsScale = scale
        axisBandFillLayer.contentsScale = scale
        axisRailStrokeLayer.contentsScale = scale
        reticleOuterLayer.contentsScale = scale
        reticleInnerLayer.contentsScale = scale
        CATransaction.commit()
    }
}

/// Compact 160×73 footer view rendering only the 3 readout rows (coordinates/drag size, color swatch + value,
/// and keyboard format hint) without ever touching or invalidating the GPU loupe surface above it.
@MainActor
private final class OverlayMagnifierFooterView: NSView {
    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let swatchRimColor: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1, 1, 1, 0.48])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.48)

    private static let truncPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()
    private static let posAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.80),
        .paragraphStyle: truncPara
    ]
    private static let dragSizeAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 1.0, alpha: 1.0),
        .paragraphStyle: truncPara
    ]
    private static let colorAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
        .foregroundColor: NSColor.white,
        .paragraphStyle: truncPara
    ]
    private static let hintAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 9.25, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 1.0, alpha: 0.92),
        .paragraphStyle: truncPara
    ]

    private var pixelCoord: (x: Int, y: Int) = (-1, -1)
    private var activeDragPixelSize: (w: Int, h: Int)?
    private var centerColor: RGBA8Color = .black
    private var colorFormat: ColorFormat = .hex
    private var languageOverride: String?
    private var cachedHintFormat: ColorFormat?
    private var cachedHintText: String = ""

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(frame: NSRect, languageOverride: String?) {
        self.languageOverride = languageOverride
        super.init(frame: frame)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setLanguageOverride(_ override: String?) {
        if languageOverride != override {
            languageOverride = override
            cachedHintFormat = nil
        }
    }

    func reset() {
        pixelCoord = (-1, -1)
        activeDragPixelSize = nil
        centerColor = .black
        cachedHintFormat = nil
    }

    func update(
        pixelCoord: (x: Int, y: Int),
        activeDragPixelSize: (w: Int, h: Int)?,
        centerColor: RGBA8Color,
        colorFormat: ColorFormat,
        languageOverride: String?
    ) {
        let dragChanged = (self.activeDragPixelSize?.w != activeDragPixelSize?.w)
            || (self.activeDragPixelSize?.h != activeDragPixelSize?.h)
        let changed = self.pixelCoord.x != pixelCoord.x
            || self.pixelCoord.y != pixelCoord.y
            || dragChanged
            || self.centerColor != centerColor
            || self.colorFormat != colorFormat
            || self.languageOverride != languageOverride

        guard changed else { return }

        self.pixelCoord = pixelCoord
        self.activeDragPixelSize = activeDragPixelSize
        self.centerColor = centerColor
        self.colorFormat = colorFormat
        if self.languageOverride != languageOverride {
            self.languageOverride = languageOverride
            self.cachedHintFormat = nil
        }

        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let width = bounds.width
        let infoY: CGFloat = 7.0

        let posRect = NSRect(x: 9.0, y: infoY, width: width - 18.0, height: 14.0)
        if let drag = activeDragPixelSize, drag.w > 0, drag.h > 0 {
            let dragStr = "\(drag.w) × \(drag.h)  (\(pixelCoord.x), \(pixelCoord.y))"
            (dragStr as NSString).draw(in: posRect, withAttributes: Self.dragSizeAttrs)
        } else {
            let posStr = "POS  \(pixelCoord.x), \(pixelCoord.y)"
            (posStr as NSString).draw(in: posRect, withAttributes: Self.posAttrs)
        }

        let colorStr = ColorFormatter.format(centerColor, as: colorFormat)
        let swatchRect = CGRect(x: 9.0, y: infoY + 19.0, width: 11.5, height: 11.5)
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: 3.0, cornerHeight: 3.0, transform: nil)
        ctx.saveGState()
        ctx.addPath(swatchPath)
        ctx.setFillColor(AnnotationCanvasRenderer.cgColor(from: centerColor, alphaOverride: 1.0))
        ctx.fillPath()
        ctx.addPath(swatchPath)
        ctx.setStrokeColor(Self.swatchRimColor)
        ctx.setLineWidth(0.75)
        ctx.strokePath()
        ctx.restoreGState()

        let colorRect = NSRect(x: swatchRect.maxX + 6.0, y: infoY + 17.5, width: width - 34.0, height: 14.5)
        (colorStr as NSString).draw(in: colorRect, withAttributes: Self.colorAttrs)

        if cachedHintFormat != colorFormat {
            cachedHintFormat = colorFormat
            cachedHintText = L10n.format(
                "overlay.magnifier.hint",
                languageOverride: languageOverride,
                colorFormat.rawValue.uppercased()
            )
        }
        let hintRect = NSRect(x: 9.0, y: infoY + 37.0, width: width - 18.0, height: 14.0)
        (cachedHintText as NSString).draw(in: hintRect, withAttributes: Self.hintAttrs)
    }
}
