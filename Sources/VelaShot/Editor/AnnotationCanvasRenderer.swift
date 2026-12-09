import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import VelaShotCore

/// High-precision non-destructive annotation, CoreImage privacy filter, Lanczos 1x downscale,
/// and Backdrop beautification compositor for VelaShot.
public enum AnnotationCanvasRenderer {
    /// Shared GPU-accelerated CoreImage context reused across filter renders.
    private static let ciContext: CIContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])

    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Native Apple Silicon / ScreenCaptureKit / Metal 32-bit BGRA little-endian bitmap layout
    /// (avoids per-pixel CPU byte-swizzling during crops, renders, and GPU texture uploads).
    private static let nativeBGRABitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    // MARK: - Public Rendering API

    /// Renders `elements`, optional `downscaleTo1x`, and optional `backdrop` onto `baseImage`.
    /// `AnnotationElement` coordinates are interpreted in logical points with top-left origin (`+Y` downward).
    public static func render(
        baseImage: CGImage,
        logicalSize: CGSize,
        captureScale: Double,
        elements: [AnnotationElement],
        backdrop: BackdropStyle? = nil,
        downscaleTo1x: Bool = false
    ) -> CGImage? {
        let pixelW = baseImage.width
        let pixelH = baseImage.height
        guard pixelW > 0, pixelH > 0 else { return nil }

        let safeScale = captureScale > 0 ? captureScale : 1.0
        let hasBackdrop = backdrop?.enabled == true
        let needsDownscale = downscaleTo1x && safeScale > 1.0

        // Zero-copy fast path when there are no annotations, no downscale, and no backdrop.
        if elements.isEmpty && !needsDownscale && !hasBackdrop {
            return baseImage
        }

        let resolvedLogicalSize: CGSize
        if logicalSize.width > 0.5 && logicalSize.height > 0.5 {
            resolvedLogicalSize = logicalSize
        } else {
            resolvedLogicalSize = CGSize(
                width: Double(pixelW) / safeScale,
                height: Double(pixelH) / safeScale
            )
        }

        let scaleX = CGFloat(pixelW) / resolvedLogicalSize.width
        let scaleY = CGFloat(pixelH) / resolvedLogicalSize.height

        var composited: CGImage
        if elements.isEmpty {
            composited = baseImage
        } else {
            guard let ctx = makeBitmapContext(width: pixelW, height: pixelH) else {
                return nil
            }

            // Draw base image 1:1 with `.copy` + `.none` (zero blending/resampling overhead).
            let fullPixelRect = CGRect(x: 0, y: 0, width: pixelW, height: pixelH)
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(baseImage, in: fullPixelRect)
            ctx.setBlendMode(.normal)
            ctx.interpolationQuality = .high

            // 1. Pixel-mutating & privacy masking elements in exact z-order.
            let pixelElements = elements.filter { isPixelMutatingKind($0.kind) }
            var pixelIdx = 0
            while pixelIdx < pixelElements.count {
                let element = pixelElements[pixelIdx]
                switch element.kind {
                case .smartErase:
                    applySmartErase(
                        element: element,
                        in: ctx,
                        pixelW: pixelW,
                        pixelH: pixelH,
                        scaleX: scaleX,
                        scaleY: scaleY
                    )
                    pixelIdx += 1
                case .mosaic:
                    applyMosaic(
                        element: element,
                        in: ctx,
                        pixelW: pixelW,
                        pixelH: pixelH,
                        scaleX: scaleX,
                        scaleY: scaleY,
                        captureScale: safeScale
                    )
                    pixelIdx += 1
                case .gaussianBlur:
                    let consumed = applyGaussianBlurRun(
                        startingAt: pixelIdx,
                        in: pixelElements,
                        ctx: ctx,
                        pixelW: pixelW,
                        pixelH: pixelH,
                        scaleX: scaleX,
                        scaleY: scaleY,
                        captureScale: safeScale
                    )
                    pixelIdx += max(1, consumed)
                case .curtain:
                    ctx.saveGState()
                    ctx.translateBy(x: 0, y: CGFloat(pixelH))
                    ctx.scaleBy(x: scaleX, y: -scaleY)
                    drawCurtain(element, in: ctx)
                    ctx.restoreGState()
                    pixelIdx += 1
                default:
                    pixelIdx += 1
                }
            }

            // 2. Unified spotlight dimming with even-odd cutouts.
            let spotlights = elements.filter { $0.kind == .spotlight && !$0.rect.standardized.isEmpty }
            if !spotlights.isEmpty {
                ctx.saveGState()
                ctx.translateBy(x: 0, y: CGFloat(pixelH))
                ctx.scaleBy(x: scaleX, y: -scaleY)
                drawSpotlights(spotlights, in: ctx, logicalSize: resolvedLogicalSize)
                ctx.restoreGState()
            }

            // 3. Vector annotations rendered with crisp anti-aliasing in logical top-left space.
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(pixelH))
            ctx.scaleBy(x: scaleX, y: -scaleY)
            ctx.setShouldAntialias(true)
            ctx.setAllowsAntialiasing(true)
            for element in elements {
                if !isPixelMutatingKind(element.kind) && element.kind != .spotlight && element.kind != .select {
                    drawVectorElement(element, in: ctx, logicalSize: resolvedLogicalSize)
                }
            }
            ctx.restoreGState()

            guard let rendered = ctx.makeImage() else { return nil }
            composited = rendered
        }

        // 4. Optional Retina 1x Lanczos downscale.
        let sizePlan = DownscalePlanner.plan(
            sourceWidthPx: composited.width,
            sourceHeightPx: composited.height,
            captureScale: safeScale,
            downscaleRetinaTo1x: downscaleTo1x
        )
        if downscaleTo1x && safeScale > 1.0 && sizePlan.didDownscale {
            if let downscaled = downscaleLanczos(
                image: composited,
                targetWidth: sizePlan.contentPixelSize.width,
                targetHeight: sizePlan.contentPixelSize.height
            ) {
                composited = downscaled
            }
        }

        // 5. Optional Backdrop beautification (gradient, padding, rounded clip, soft drop shadow).
        if let backdrop = backdrop, backdrop.enabled {
            let outputScale = sizePlan.outputScaleFactor
            if let beautified = applyBackdrop(
                to: composited,
                backdrop: backdrop,
                outputScale: outputScale
            ) {
                composited = beautified
            }
        }

        return composited
    }

    /// Crops `image` to `pixelRect` (top-left origin physical pixel coordinates), clamped safely to bounds.
    /// Always materializes a tightly-sized detached bitmap copy so the cropped image never retains a parent 5K IOSurface.
    public static func crop(image: CGImage, pixelRect: PixelRect) -> CGImage? {
        let clamped = pixelRect.clamped(toWidth: image.width, height: image.height)
        guard !clamped.isEmpty else { return nil }
        let cgRect = CGRect(
            x: clamped.x,
            y: clamped.y,
            width: clamped.width,
            height: clamped.height
        )
        guard let sub = image.cropping(to: cgRect),
              let ctx = makeBitmapContext(width: clamped.width, height: clamped.height) else {
            return nil
        }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: clamped.width, height: clamped.height))
        return ctx.makeImage()
    }

    /// Trims pixels from the top and bottom edges of `image` (used for scrolling screenshot cleanup).
    /// Returns a detached bitmap copy when trimming occurs so the untrimmed full-height source image can be freed.
    public static func trimVertical(image: CGImage, trimTopPixels: Int, trimBottomPixels: Int) -> CGImage? {
        let safeTop = max(0, trimTopPixels)
        let safeBottom = max(0, trimBottomPixels)
        let remainingHeight = image.height - safeTop - safeBottom
        guard image.width > 0, remainingHeight > 0 else { return nil }
        if safeTop == 0 && safeBottom == 0 {
            return image
        }
        let pixelRect = PixelRect(
            x: 0,
            y: safeTop,
            width: image.width,
            height: remainingHeight
        )
        return crop(image: image, pixelRect: pixelRect)
    }

    /// Measures the logical bounding size required for `text` at `fontSize` (CJK & multiline safe),
    /// matching `drawTextElement(_:in:logicalSize:)` typographic layout.
    static func measureTextSize(
        text: String,
        fontSize: Double,
        filled: Bool,
        maxWidth: CGFloat
    ) -> CGSize {
        let clampedFont = CGFloat(max(8.0, min(144.0, fontSize)))
        let font = NSFont.systemFont(ofSize: clampedFont, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = max(2.0, clampedFont * 0.14)

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            .paragraphStyle: paragraph
        ]

        // Include a trailing space when text ends with a newline so CTFramesetter counts the new blank line.
        let sample: String
        if text.isEmpty {
            sample = " "
        } else if text.hasSuffix("\n") {
            sample = text + " "
        } else {
            sample = text
        }

        let attrString = NSAttributedString(string: sample, attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)

        let paddingX: CGFloat = filled ? 8.0 : 2.0
        let paddingY: CGFloat = filled ? 4.0 : 2.0
        let constrainedWidth = max(24.0, maxWidth - paddingX * 2.0)

        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRangeMake(0, attrString.length),
            nil,
            CGSize(width: constrainedWidth, height: .greatestFiniteMagnitude),
            nil
        )

        return CGSize(
            width: max(48.0, ceil(suggested.width) + paddingX * 2.0 + 6.0),
            height: max(ceil(clampedFont * 1.45), ceil(suggested.height) + paddingY * 2.0 + 4.0)
        )
    }

    /// Fast O(W+H) four-way pixel edge measurement extracting ONLY a 1px horizontal row and 1px vertical column
    /// centered on `(px, py)` instead of copying an entire 5K/6K display into a full `PixelBuffer`.
    static func measureRulerCross(
        in image: CGImage,
        atX px: Int,
        y py: Int,
        scaleFactor: Double
    ) -> PixelRulerMeasurement? {
        guard image.width > 0, image.height > 0 else { return nil }
        let clampedX = max(0, min(image.width - 1, px))
        let clampedY = max(0, min(image.height - 1, py))
        let maxRadius = 8_192

        let hStartX = max(0, clampedX - maxRadius)
        let hEndX = min(image.width, clampedX + maxRadius + 1)
        let hW = hEndX - hStartX

        let vStartY = max(0, clampedY - maxRadius)
        let vEndY = min(image.height, clampedY + maxRadius + 1)
        let vH = vEndY - vStartY

        guard hW > 0, vH > 0,
              let rowCrop = image.cropping(to: CGRect(x: hStartX, y: clampedY, width: hW, height: 1)),
              let colCrop = image.cropping(to: CGRect(x: clampedX, y: vStartY, width: 1, height: vH)),
              let rowBuffer = PixelBufferBridge.makePixelBuffer(from: rowCrop),
              let colBuffer = PixelBufferBridge.makePixelBuffer(from: colCrop),
              let hMeas = PixelRulerEngine.measure(
                  in: rowBuffer,
                  atX: clampedX - hStartX,
                  y: 0,
                  scaleFactor: scaleFactor
              ),
              let vMeas = PixelRulerEngine.measure(
                  in: colBuffer,
                  atX: 0,
                  y: clampedY - vStartY,
                  scaleFactor: scaleFactor
              ) else {
            return nil
        }

        return PixelRulerMeasurement(
            originX: clampedX,
            originY: clampedY,
            leftDistancePx: hMeas.leftDistancePx,
            rightDistancePx: hMeas.rightDistancePx,
            upDistancePx: vMeas.upDistancePx,
            downDistancePx: vMeas.downDistancePx,
            scaleFactor: scaleFactor
        )
    }

    // MARK: - Shared Internal Helpers (Reused by Overlay & Standalone Editor Live Views)

    static func isPixelMutatingKind(_ kind: AnnotationToolKind) -> Bool {
        switch kind {
        case .smartErase, .mosaic, .gaussianBlur, .curtain:
            return true
        default:
            return false
        }
    }

    static func cgColor(from rgba: RGBA8Color, alphaOverride: CGFloat? = nil) -> CGColor {
        let r = CGFloat(rgba.r) / 255.0
        let g = CGFloat(rgba.g) / 255.0
        let b = CGFloat(rgba.b) / 255.0
        let a = alphaOverride ?? (CGFloat(rgba.a) / 255.0)
        return CGColor(colorSpace: sRGBColorSpace, components: [r, g, b, a])
            ?? CGColor(red: r, green: g, blue: b, alpha: a)
    }

    static func nsColor(from rgba: RGBA8Color, alphaOverride: CGFloat? = nil) -> NSColor {
        let r = CGFloat(rgba.r) / 255.0
        let g = CGFloat(rgba.g) / 255.0
        let b = CGFloat(rgba.b) / 255.0
        let a = alphaOverride ?? (CGFloat(rgba.a) / 255.0)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// Draws a privacy curtain band in flipped logical top-left coordinates.
    static func drawCurtain(_ element: AnnotationElement, in ctx: CGContext) {
        let std = element.rect.standardized
        guard !std.isEmpty else { return }
        let rect = CGRect(x: std.x, y: std.y, width: std.width, height: std.height)

        ctx.saveGState()
        let cornerRadius = min(4.0, min(rect.width, rect.height) * 0.25)
        let clipPath = CGPath(
            roundedRect: rect,
            cornerWidth: cornerRadius,
            cornerHeight: cornerRadius,
            transform: nil
        )
        ctx.addPath(clipPath)
        ctx.clip()

        // Solid opaque base guarantees 100% privacy redaction of underlying pixels.
        let baseColor = cgColor(from: element.color, alphaOverride: 1.0)
        ctx.setFillColor(baseColor)
        ctx.fill(rect)

        // Determine contrasting stripe tint based on base luminance.
        let luma = (0.299 * Double(element.color.r) + 0.587 * Double(element.color.g) + 0.114 * Double(element.color.b)) / 255.0
        let stripeRGB: CGFloat = luma > 0.55 ? 0.0 : 1.0
        let stripeAlpha = CGFloat(min(0.24, max(0.08, element.intensity * 0.22)))

        // Subtle frosted gradient sheen across the curtain band.
        let topSheen = CGColor(colorSpace: sRGBColorSpace, components: [stripeRGB, stripeRGB, stripeRGB, stripeAlpha * 0.65])
        let bottomSheen = CGColor(colorSpace: sRGBColorSpace, components: [stripeRGB, stripeRGB, stripeRGB, 0.0])
        if let topSheen, let bottomSheen,
           let gradient = CGGradient(colorsSpace: sRGBColorSpace, colors: [topSheen, bottomSheen] as CFArray, locations: [0.0, 1.0]) {
            let start = CGPoint(x: rect.minX, y: rect.minY)
            let end = element.isHorizontal
                ? CGPoint(x: rect.minX, y: rect.maxY)
                : CGPoint(x: rect.maxX, y: rect.minY)
            ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
        }

        // Crisp diagonal stripe pattern inside clipped rect.
        ctx.setStrokeColor(CGColor(colorSpace: sRGBColorSpace, components: [stripeRGB, stripeRGB, stripeRGB, stripeAlpha]) ?? baseColor)
        ctx.setLineWidth(1.5)
        let spacing: CGFloat = 9.0
        let span = rect.width + rect.height
        ctx.beginPath()
        var offset: CGFloat = -rect.height
        while offset <= span {
            if element.isHorizontal {
                ctx.move(to: CGPoint(x: rect.minX + offset, y: rect.minY))
                ctx.addLine(to: CGPoint(x: rect.minX + offset + rect.height, y: rect.maxY))
            } else {
                ctx.move(to: CGPoint(x: rect.minX + offset, y: rect.maxY))
                ctx.addLine(to: CGPoint(x: rect.minX + offset + rect.height, y: rect.minY))
            }
            offset += spacing
        }
        ctx.strokePath()

        // Subtle framing hairline.
        ctx.addPath(clipPath)
        ctx.setStrokeColor(CGColor(colorSpace: sRGBColorSpace, components: [stripeRGB, stripeRGB, stripeRGB, 0.25]) ?? baseColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// Draws unified spotlight dimming overlay with even-odd cutouts in flipped logical top-left coordinates.
    static func drawSpotlights(
        _ spotlights: [AnnotationElement],
        in ctx: CGContext,
        logicalSize: CGSize
    ) {
        guard !spotlights.isEmpty else { return }
        let maxIntensity = spotlights.map(\.intensity).max() ?? 0.65
        let dimAlpha = CGFloat(min(0.95, max(0.1, maxIntensity)))

        ctx.saveGState()
        let path = CGMutablePath()
        path.addRect(CGRect(origin: .zero, size: logicalSize))

        var cutoutPaths: [CGPath] = []
        for spot in spotlights {
            let r = spot.rect.standardized
            guard !r.isEmpty else { continue }
            let cgRect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            let corner = min(6.0, min(cgRect.width, cgRect.height) * 0.2)
            let rounded = CGPath(roundedRect: cgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)
            path.addPath(rounded)
            cutoutPaths.append(rounded)
        }

        ctx.addPath(path)
        ctx.setFillColor(CGColor(colorSpace: sRGBColorSpace, components: [0, 0, 0, dimAlpha]) ?? CGColor(red: 0, green: 0, blue: 0, alpha: dimAlpha))
        ctx.fillPath(using: .evenOdd)

        // Subtle luminous rim around every spotlight cutout.
        ctx.setStrokeColor(CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 0.35]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.35))
        ctx.setLineWidth(1.0)
        for cutout in cutoutPaths {
            ctx.addPath(cutout)
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    /// Draws a single vector annotation element in flipped logical top-left coordinates.
    static func drawVectorElement(
        _ element: AnnotationElement,
        in ctx: CGContext,
        logicalSize: CGSize
    ) {
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let strokeW = CGFloat(max(0.5, element.strokeWidth))
        let color = cgColor(from: element.color)

        switch element.kind {
        case .rectangle:
            let r = element.rect.standardized
            guard !r.isEmpty else { return }
            let cgRect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            if element.filled {
                ctx.setFillColor(color)
                ctx.fill(cgRect)
            } else {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(strokeW)
                ctx.setLineJoin(.round)
                ctx.stroke(cgRect)
            }

        case .ellipse:
            let r = element.rect.standardized
            guard !r.isEmpty else { return }
            let cgRect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            if element.filled {
                ctx.setFillColor(color)
                ctx.fillEllipse(in: cgRect)
            } else {
                ctx.setStrokeColor(color)
                ctx.setLineWidth(strokeW)
                ctx.strokeEllipse(in: cgRect)
            }

        case .line:
            ctx.setStrokeColor(color)
            ctx.setLineWidth(strokeW)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: element.startPoint.x, y: element.startPoint.y))
            ctx.addLine(to: CGPoint(x: element.endPoint.x, y: element.endPoint.y))
            ctx.strokePath()

        case .arrow:
            drawArrow(element, in: ctx, color: color, strokeWidth: strokeW)

        case .freehand:
            drawFreehandPath(element.points, in: ctx, color: color, strokeWidth: strokeW)

        case .highlighter:
            let wideWidth = max(12.0, strokeW * 4.0)
            ctx.setAlpha(0.38)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            let opaqueColor = cgColor(from: element.color, alphaOverride: 1.0)
            drawFreehandPath(element.points, in: ctx, color: opaqueColor, strokeWidth: wideWidth)
            ctx.endTransparencyLayer()

        case .text:
            drawTextElement(element, in: ctx, logicalSize: logicalSize)

        case .stepCounter:
            drawStepCounter(element, in: ctx)

        case .ruler:
            drawRulerElement(element, in: ctx, logicalSize: logicalSize)

        case .select, .mosaic, .gaussianBlur, .spotlight, .smartErase, .curtain:
            break
        }
    }

    // MARK: - Pixel-Mutating & CoreImage Passes (O(patch) Direct ROI Extraction)

    /// Extracts a zero-swizzle, zero-fill-free native BGRA8888 `CGImage` directly from `ctx.data` for CoreImage filters.
    private static func extractROICGImage(
        from ctx: CGContext,
        topLeftRect: PixelRect
    ) -> CGImage? {
        let clamped = topLeftRect.clamped(toWidth: ctx.width, height: ctx.height)
        guard !clamped.isEmpty, let srcBase = ctx.data else { return nil }
        let srcStride = ctx.bytesPerRow
        let dstStride = clamped.width * 4
        let (totalBytes, overflow) = dstStride.multipliedReportingOverflow(by: clamped.height)
        guard !overflow, srcStride >= (clamped.x + clamped.width) * 4, totalBytes > 0 else { return nil }

        guard let rawBuffer = malloc(totalBytes) else { return nil }
        if clamped.x == 0 && dstStride == srcStride {
            memcpy(rawBuffer, srcBase.advanced(by: clamped.y * srcStride), totalBytes)
        } else {
            for row in 0..<clamped.height {
                let srcOffset = (clamped.y + row) * srcStride + clamped.x * 4
                let dstOffset = row * dstStride
                memcpy(rawBuffer.advanced(by: dstOffset), srcBase.advanced(by: srcOffset), dstStride)
            }
        }

        guard let provider = CGDataProvider(
            dataInfo: rawBuffer,
            data: rawBuffer,
            size: totalBytes,
            releaseData: { info, _, _ in
                free(info)
            }
        ) else {
            free(rawBuffer)
            return nil
        }

        return CGImage(
            width: clamped.width,
            height: clamped.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstStride,
            space: sRGBColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: nativeBGRABitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Performs Smart Erase IDW border reconstruction (`borderSampleThickness = 3`) in-place directly on
    /// `ctx.data` (native BGRA8) using `SIMD4<Float>`, eliminating intermediate RGBA copies & swizzling.
    private static func applySmartErase(
        element: AnnotationElement,
        in ctx: CGContext,
        pixelW: Int,
        pixelH: Int,
        scaleX: CGFloat,
        scaleY: CGFloat
    ) {
        let targetPixelRect = topLeftPixelRect(
            from: element.rect.standardized,
            scaleX: scaleX,
            scaleY: scaleY,
            maxWidth: pixelW,
            maxHeight: pixelH
        )
        guard !targetPixelRect.isEmpty, let basePtr = ctx.data else { return }

        let stride = ctx.bytesPerRow
        guard stride >= pixelW * 4 else { return }
        let bytes = basePtr.assumingMemoryBound(to: UInt8.self)

        let x0 = targetPixelRect.minX
        let x1 = targetPixelRect.maxX
        let y0 = targetPixelRect.minY
        let y1 = targetPixelRect.maxY
        let rectW = x1 - x0
        let rectH = y1 - y0
        let thickness = 3

        let hasTop = y0 > 0
        let hasBottom = y1 < pixelH
        let hasLeft = x0 > 0
        let hasRight = x1 < pixelW
        guard hasTop || hasBottom || hasLeft || hasRight else { return }

        let topStartY = max(0, y0 - thickness)
        let topEndY = y0
        let topCenterY = Float(topStartY + topEndY - 1) * 0.5

        let bottomStartY = y1
        let bottomEndY = min(pixelH, y1 + thickness)
        let bottomCenterY = Float(bottomStartY + bottomEndY - 1) * 0.5

        let leftStartX = max(0, x0 - thickness)
        let leftEndX = x0
        let leftCenterX = Float(leftStartX + leftEndX - 1) * 0.5

        let rightStartX = x1
        let rightEndX = min(pixelW, x1 + thickness)
        let rightCenterX = Float(rightStartX + rightEndX - 1) * 0.5

        var topSamples = [SIMD4<Float>](repeating: .zero, count: hasTop ? rectW : 0)
        if hasTop {
            let invCount = 1.0 / Float(topEndY - topStartY)
            for col in 0..<rectW {
                let pxOff = (x0 + col) * 4
                var acc = SIMD4<Float>.zero
                for py in topStartY..<topEndY {
                    let off = py * stride + pxOff
                    acc += SIMD4<Float>(
                        Float(bytes[off]),
                        Float(bytes[off + 1]),
                        Float(bytes[off + 2]),
                        Float(bytes[off + 3])
                    )
                }
                topSamples[col] = acc * invCount
            }
        }

        var bottomSamples = [SIMD4<Float>](repeating: .zero, count: hasBottom ? rectW : 0)
        if hasBottom {
            let invCount = 1.0 / Float(bottomEndY - bottomStartY)
            for col in 0..<rectW {
                let pxOff = (x0 + col) * 4
                var acc = SIMD4<Float>.zero
                for py in bottomStartY..<bottomEndY {
                    let off = py * stride + pxOff
                    acc += SIMD4<Float>(
                        Float(bytes[off]),
                        Float(bytes[off + 1]),
                        Float(bytes[off + 2]),
                        Float(bytes[off + 3])
                    )
                }
                bottomSamples[col] = acc * invCount
            }
        }

        var leftSamples = [SIMD4<Float>](repeating: .zero, count: hasLeft ? rectH : 0)
        if hasLeft {
            let invCount = 1.0 / Float(leftEndX - leftStartX)
            for row in 0..<rectH {
                let rowBase = (y0 + row) * stride
                var acc = SIMD4<Float>.zero
                for px in leftStartX..<leftEndX {
                    let off = rowBase + px * 4
                    acc += SIMD4<Float>(
                        Float(bytes[off]),
                        Float(bytes[off + 1]),
                        Float(bytes[off + 2]),
                        Float(bytes[off + 3])
                    )
                }
                leftSamples[row] = acc * invCount
            }
        }

        var rightSamples = [SIMD4<Float>](repeating: .zero, count: hasRight ? rectH : 0)
        if hasRight {
            let invCount = 1.0 / Float(rightEndX - rightStartX)
            for row in 0..<rectH {
                let rowBase = (y0 + row) * stride
                var acc = SIMD4<Float>.zero
                for px in rightStartX..<rightEndX {
                    let off = rowBase + px * 4
                    acc += SIMD4<Float>(
                        Float(bytes[off]),
                        Float(bytes[off + 1]),
                        Float(bytes[off + 2]),
                        Float(bytes[off + 3])
                    )
                }
                rightSamples[row] = acc * invCount
            }
        }

        var leftWeights = [Float](repeating: 0.0, count: hasLeft ? rectW : 0)
        if hasLeft {
            for col in 0..<rectW {
                leftWeights[col] = 1.0 / max(1.0, Float(x0 + col) - leftCenterX)
            }
        }

        var rightWeights = [Float](repeating: 0.0, count: hasRight ? rectW : 0)
        if hasRight {
            for col in 0..<rectW {
                rightWeights[col] = 1.0 / max(1.0, rightCenterX - Float(x0 + col))
            }
        }

        let zeroVec = SIMD4<Float>.zero
        let maxVec = SIMD4<Float>(repeating: 255.0)

        topSamples.withUnsafeBufferPointer { topBuf in
            bottomSamples.withUnsafeBufferPointer { bottomBuf in
                leftSamples.withUnsafeBufferPointer { leftBuf in
                    rightSamples.withUnsafeBufferPointer { rightBuf in
                        leftWeights.withUnsafeBufferPointer { leftWBuf in
                            rightWeights.withUnsafeBufferPointer { rightWBuf in
                                let topPtr = topBuf.baseAddress
                                let bottomPtr = bottomBuf.baseAddress
                                let leftPtr = leftBuf.baseAddress
                                let rightPtr = rightBuf.baseAddress
                                let leftWPtr = leftWBuf.baseAddress
                                let rightWPtr = rightWBuf.baseAddress

                                for row in 0..<rectH {
                                    let py = y0 + row
                                    let pyF = Float(py)
                                    let wTop: Float = hasTop ? 1.0 / max(1.0, pyF - topCenterY) : 0.0
                                    let wBottom: Float = hasBottom ? 1.0 / max(1.0, bottomCenterY - pyF) : 0.0
                                    let leftSample = hasLeft ? leftPtr![row] : zeroVec
                                    let rightSample = hasRight ? rightPtr![row] : zeroVec
                                    let rowBase = bytes.advanced(by: py * stride)

                                    var col = 0
                                    var dstOff = x0 * 4
                                    while col < rectW {
                                        var acc = zeroVec
                                        var wSum: Float = 0.0

                                        if hasTop {
                                            acc += topPtr![col] * wTop
                                            wSum += wTop
                                        }
                                        if hasBottom {
                                            acc += bottomPtr![col] * wBottom
                                            wSum += wBottom
                                        }
                                        if hasLeft {
                                            let wLeft = leftWPtr![col]
                                            acc += leftSample * wLeft
                                            wSum += wLeft
                                        }
                                        if hasRight {
                                            let wRight = rightWPtr![col]
                                            acc += rightSample * wRight
                                            wSum += wRight
                                        }

                                        if wSum > 0 {
                                            let res = (acc * (1.0 / wSum))
                                                .rounded(.toNearestOrAwayFromZero)
                                                .clamped(lowerBound: zeroVec, upperBound: maxVec)
                                            rowBase[dstOff] = UInt8(res[0])
                                            rowBase[dstOff + 1] = UInt8(res[1])
                                            rowBase[dstOff + 2] = UInt8(res[2])
                                            rowBase[dstOff + 3] = UInt8(res[3])
                                        }
                                        col += 1
                                        dstOff += 4
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func applyMosaic(
        element: AnnotationElement,
        in ctx: CGContext,
        pixelW: Int,
        pixelH: Int,
        scaleX: CGFloat,
        scaleY: CGFloat,
        captureScale: Double
    ) {
        let targetTopLeft = topLeftPixelRect(
            from: element.rect.standardized,
            scaleX: scaleX,
            scaleY: scaleY,
            maxWidth: pixelW,
            maxHeight: pixelH
        )
        let clipBottomLeft = bottomLeftPixelRect(
            from: element.rect.standardized,
            pixelH: pixelH,
            scaleX: scaleX,
            scaleY: scaleY,
            maxWidth: pixelW,
            maxHeight: pixelH
        )
        guard !targetTopLeft.isEmpty,
              !clipBottomLeft.isEmpty,
              let filter = CIFilter(name: "CIPixellate") else {
            return
        }

        let clampedIntensity = min(0.95, max(0.1, element.intensity))
        let blockScale = max(4.0, (4.0 + clampedIntensity * 22.0) * max(1.0, captureScale))
        let pad = max(1, Int(ceil(blockScale)))
        let maxBandHeight = 8_192

        // Band-tiling guarantees CoreImage/Metal never exceeds 16,384 px texture limits even on gigantic scrolling captures.
        var bandTopY = targetTopLeft.minY
        while bandTopY < targetTopLeft.maxY {
            let bandH = min(maxBandHeight, targetTopLeft.maxY - bandTopY)
            let bandBottomY = bandTopY + bandH

            let roiX = max(0, targetTopLeft.minX - pad)
            let roiY = max(0, bandTopY - pad)
            let roiMaxX = min(pixelW, targetTopLeft.maxX + pad)
            let roiMaxY = min(pixelH, bandBottomY + pad)
            let roiW = roiMaxX - roiX
            let roiH = roiMaxY - roiY

            if roiW > 0, roiH > 0,
               let roiImage = extractROICGImage(from: ctx, topLeftRect: PixelRect(x: roiX, y: roiY, width: roiW, height: roiH)) {
                let ciImage = CIImage(cgImage: roiImage)
                let clamped = ciImage.clampedToExtent()

                // Local target coordinates in ROI bottom-left CoreImage space.
                let localTargetCI = CGRect(
                    x: targetTopLeft.minX - roiX,
                    y: roiMaxY - bandBottomY,
                    width: targetTopLeft.width,
                    height: bandH
                )
                // Anchor pixellation phase to the overall element bottom-left so band seams align seamlessly.
                let phaseOffsetY = CGFloat(targetTopLeft.maxY - bandBottomY)
                let centerCI = CIVector(x: localTargetCI.minX, y: localTargetCI.minY - phaseOffsetY)

                filter.setValue(clamped, forKey: kCIInputImageKey)
                filter.setValue(blockScale, forKey: kCIInputScaleKey)
                filter.setValue(centerCI, forKey: kCIInputCenterKey)

                if let output = filter.outputImage {
                    let cropCI = localTargetCI.intersection(ciImage.extent)
                    if !cropCI.isEmpty,
                       let filteredPatch = ciContext.createCGImage(output.cropped(to: cropCI), from: cropCI) {
                        let dstBottomLeft = CGRect(
                            x: targetTopLeft.minX,
                            y: pixelH - bandBottomY,
                            width: targetTopLeft.width,
                            height: bandH
                        )
                        ctx.saveGState()
                        ctx.clip(to: clipBottomLeft)
                        ctx.interpolationQuality = .none
                        ctx.draw(filteredPatch, in: dstBottomLeft)
                        ctx.restoreGState()
                    }
                }
            }

            bandTopY = bandBottomY
        }
    }

    /// Batches consecutive non-interfering `.gaussianBlur` elements sharing the same radius into a single
    /// CoreImage GPU pass whenever their combined padded ROI is compact (<= 8,192 px & <= 1.5x sum area),
    /// while preserving exact z-order semantics and falling back to banded single-element blur otherwise.
    private static func applyGaussianBlurRun(
        startingAt startIdx: Int,
        in pixelElements: [AnnotationElement],
        ctx: CGContext,
        pixelW: Int,
        pixelH: Int,
        scaleX: CGFloat,
        scaleY: CGFloat,
        captureScale: Double
    ) -> Int {
        let first = pixelElements[startIdx]
        let clampedIntensity = min(0.95, max(0.1, first.intensity))
        let radius = max(2.0, (4.0 + clampedIntensity * 24.0) * max(1.0, captureScale))
        let pad = max(1, Int(ceil(3.0 * radius)))
        let maxBatchDim = 8_192

        struct BlurEntry {
            let target: PixelRect
            let roi: PixelRect
            let clipBottomLeft: CGRect
        }

        var batch: [BlurEntry] = []
        var unionTargetMinX = Int.max
        var unionTargetMinY = Int.max
        var unionTargetMaxX = 0
        var unionTargetMaxY = 0
        var unionROIMinX = Int.max
        var unionROIMinY = Int.max
        var unionROIMaxX = 0
        var unionROIMaxY = 0
        var sumROIArea: Int64 = 0
        var consumed = 0

        var cursor = startIdx
        while cursor < pixelElements.count {
            let candidate = pixelElements[cursor]
            guard candidate.kind == .gaussianBlur else { break }
            let candIntensity = min(0.95, max(0.1, candidate.intensity))
            guard abs(candIntensity - clampedIntensity) < 1e-6 else { break }

            let target = topLeftPixelRect(
                from: candidate.rect.standardized,
                scaleX: scaleX,
                scaleY: scaleY,
                maxWidth: pixelW,
                maxHeight: pixelH
            )
            let clipBL = bottomLeftPixelRect(
                from: candidate.rect.standardized,
                pixelH: pixelH,
                scaleX: scaleX,
                scaleY: scaleY,
                maxWidth: pixelW,
                maxHeight: pixelH
            )
            if target.isEmpty || clipBL.isEmpty {
                consumed += 1
                cursor += 1
                continue
            }

            let roiX = max(0, target.minX - pad)
            let roiY = max(0, target.minY - pad)
            let roiMaxX = min(pixelW, target.maxX + pad)
            let roiMaxY = min(pixelH, target.maxY + pad)
            let roi = PixelRect(x: roiX, y: roiY, width: roiMaxX - roiX, height: roiMaxY - roiY)
            guard !roi.isEmpty else {
                consumed += 1
                cursor += 1
                continue
            }

            // Never batch if any earlier element's mutated target falls inside this element's blur kernel ROI.
            var interferes = false
            for prev in batch {
                if prev.target.minX < roi.maxX && prev.target.maxX > roi.minX &&
                    prev.target.minY < roi.maxY && prev.target.maxY > roi.minY {
                    interferes = true
                    break
                }
            }
            if interferes {
                break
            }

            let nextROIMinX = min(unionROIMinX, roi.minX)
            let nextROIMinY = min(unionROIMinY, roi.minY)
            let nextROIMaxX = max(unionROIMaxX, roi.maxX)
            let nextROIMaxY = max(unionROIMaxY, roi.maxY)
            let nextROIW = nextROIMaxX - nextROIMinX
            let nextROIH = nextROIMaxY - nextROIMinY
            let nextSumArea = sumROIArea + Int64(roi.width) * Int64(roi.height)
            let nextUnionArea = Int64(nextROIW) * Int64(nextROIH)

            if nextROIW > maxBatchDim || nextROIH > maxBatchDim {
                break
            }
            if !batch.isEmpty && nextUnionArea * 2 > nextSumArea * 3 {
                break
            }

            batch.append(BlurEntry(target: target, roi: roi, clipBottomLeft: clipBL))
            unionTargetMinX = min(unionTargetMinX, target.minX)
            unionTargetMinY = min(unionTargetMinY, target.minY)
            unionTargetMaxX = max(unionTargetMaxX, target.maxX)
            unionTargetMaxY = max(unionTargetMaxY, target.maxY)
            unionROIMinX = nextROIMinX
            unionROIMinY = nextROIMinY
            unionROIMaxX = nextROIMaxX
            unionROIMaxY = nextROIMaxY
            sumROIArea = nextSumArea
            consumed += 1
            cursor += 1
        }

        if batch.count >= 2, let filter = CIFilter(name: "CIGaussianBlur") {
            let unionROI = PixelRect(
                x: unionROIMinX,
                y: unionROIMinY,
                width: unionROIMaxX - unionROIMinX,
                height: unionROIMaxY - unionROIMinY
            )
            let unionTargetW = unionTargetMaxX - unionTargetMinX
            let unionTargetH = unionTargetMaxY - unionTargetMinY
            if let roiImage = extractROICGImage(from: ctx, topLeftRect: unionROI) {
                let ciImage = CIImage(cgImage: roiImage)
                filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
                filter.setValue(radius, forKey: kCIInputRadiusKey)

                let localUnionTargetCI = CGRect(
                    x: unionTargetMinX - unionROI.minX,
                    y: unionROI.maxY - unionTargetMaxY,
                    width: unionTargetW,
                    height: unionTargetH
                )
                if let output = filter.outputImage {
                    let cropCI = localUnionTargetCI.intersection(ciImage.extent)
                    if !cropCI.isEmpty,
                       let blurredUnion = ciContext.createCGImage(output.cropped(to: cropCI), from: cropCI) {
                        let unionDstBottomLeft = CGRect(
                            x: unionTargetMinX,
                            y: pixelH - unionTargetMaxY,
                            width: unionTargetW,
                            height: unionTargetH
                        )
                        let clipPath = CGMutablePath()
                        for entry in batch {
                            clipPath.addRect(entry.clipBottomLeft)
                        }
                        ctx.saveGState()
                        ctx.addPath(clipPath)
                        ctx.clip()
                        ctx.interpolationQuality = .high
                        ctx.draw(blurredUnion, in: unionDstBottomLeft)
                        ctx.restoreGState()
                        return consumed
                    }
                }
            }
        }

        // Single element (or fallback when oversized / interfering / sparse): use exact banded blur.
        applyGaussianBlur(
            element: first,
            in: ctx,
            pixelW: pixelW,
            pixelH: pixelH,
            scaleX: scaleX,
            scaleY: scaleY,
            captureScale: captureScale
        )
        return 1
    }

    private static func applyGaussianBlur(
        element: AnnotationElement,
        in ctx: CGContext,
        pixelW: Int,
        pixelH: Int,
        scaleX: CGFloat,
        scaleY: CGFloat,
        captureScale: Double
    ) {
        let targetTopLeft = topLeftPixelRect(
            from: element.rect.standardized,
            scaleX: scaleX,
            scaleY: scaleY,
            maxWidth: pixelW,
            maxHeight: pixelH
        )
        let clipBottomLeft = bottomLeftPixelRect(
            from: element.rect.standardized,
            pixelH: pixelH,
            scaleX: scaleX,
            scaleY: scaleY,
            maxWidth: pixelW,
            maxHeight: pixelH
        )
        guard !targetTopLeft.isEmpty,
              !clipBottomLeft.isEmpty,
              let filter = CIFilter(name: "CIGaussianBlur") else {
            return
        }

        let clampedIntensity = min(0.95, max(0.1, element.intensity))
        let radius = max(2.0, (4.0 + clampedIntensity * 24.0) * max(1.0, captureScale))
        let pad = max(1, Int(ceil(3.0 * radius)))
        let maxBandHeight = 8_192

        var bandTopY = targetTopLeft.minY
        while bandTopY < targetTopLeft.maxY {
            let bandH = min(maxBandHeight, targetTopLeft.maxY - bandTopY)
            let bandBottomY = bandTopY + bandH

            let roiX = max(0, targetTopLeft.minX - pad)
            let roiY = max(0, bandTopY - pad)
            let roiMaxX = min(pixelW, targetTopLeft.maxX + pad)
            let roiMaxY = min(pixelH, bandBottomY + pad)
            let roiW = roiMaxX - roiX
            let roiH = roiMaxY - roiY

            if roiW > 0, roiH > 0,
               let roiImage = extractROICGImage(from: ctx, topLeftRect: PixelRect(x: roiX, y: roiY, width: roiW, height: roiH)) {
                let ciImage = CIImage(cgImage: roiImage)
                // Clamping to extent prevents dark/transparent edge bleeding around image borders.
                let clamped = ciImage.clampedToExtent()

                filter.setValue(clamped, forKey: kCIInputImageKey)
                filter.setValue(radius, forKey: kCIInputRadiusKey)

                let localTargetCI = CGRect(
                    x: targetTopLeft.minX - roiX,
                    y: roiMaxY - bandBottomY,
                    width: targetTopLeft.width,
                    height: bandH
                )

                if let output = filter.outputImage {
                    let cropCI = localTargetCI.intersection(ciImage.extent)
                    if !cropCI.isEmpty,
                       let blurredPatch = ciContext.createCGImage(output.cropped(to: cropCI), from: cropCI) {
                        let dstBottomLeft = CGRect(
                            x: targetTopLeft.minX,
                            y: pixelH - bandBottomY,
                            width: targetTopLeft.width,
                            height: bandH
                        )
                        ctx.saveGState()
                        ctx.clip(to: clipBottomLeft)
                        ctx.interpolationQuality = .high
                        ctx.draw(blurredPatch, in: dstBottomLeft)
                        ctx.restoreGState()
                    }
                }
            }

            bandTopY = bandBottomY
        }
    }

    // MARK: - Vector Primitives

    private static func drawArrow(
        _ element: AnnotationElement,
        in ctx: CGContext,
        color: CGColor,
        strokeWidth: CGFloat
    ) {
        let start = CGPoint(x: element.startPoint.x, y: element.startPoint.y)
        let end = CGPoint(x: element.endPoint.x, y: element.endPoint.y)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)

        guard length >= 0.5 else {
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(
                x: start.x - strokeWidth * 0.5,
                y: start.y - strokeWidth * 0.5,
                width: strokeWidth,
                height: strokeWidth
            ))
            return
        }

        let ux = dx / length
        let uy = dy / length
        let px = -uy
        let py = ux

        let headLength = min(length * 0.6, max(12.0, strokeWidth * 4.4 + 6.0))
        let headHalfWidth = headLength * 0.36
        let notchLength = headLength * 0.78

        let shaftEnd = CGPoint(
            x: end.x - ux * (headLength * 0.7),
            y: end.y - uy * (headLength * 0.7)
        )

        // Draw shaft.
        if length > headLength * 0.72 {
            ctx.setStrokeColor(color)
            ctx.setLineWidth(strokeWidth)
            ctx.setLineCap(.round)
            ctx.beginPath()
            ctx.move(to: start)
            ctx.addLine(to: shaftEnd)
            ctx.strokePath()
        }

        // Draw crisp notched arrowhead.
        let leftWing = CGPoint(
            x: end.x - ux * headLength + px * headHalfWidth,
            y: end.y - uy * headLength + py * headHalfWidth
        )
        let rightWing = CGPoint(
            x: end.x - ux * headLength - px * headHalfWidth,
            y: end.y - uy * headLength - py * headHalfWidth
        )
        let notch = CGPoint(
            x: end.x - ux * notchLength,
            y: end.y - uy * notchLength
        )

        ctx.setFillColor(color)
        ctx.beginPath()
        ctx.move(to: end)
        ctx.addLine(to: leftWing)
        ctx.addLine(to: notch)
        ctx.addLine(to: rightWing)
        ctx.closePath()
        ctx.fillPath()
    }

    private static func drawFreehandPath(
        _ points: [Point2D],
        in ctx: CGContext,
        color: CGColor,
        strokeWidth: CGFloat
    ) {
        guard !points.isEmpty else { return }
        if points.count == 1 {
            let p = points[0]
            let r = strokeWidth * 0.5
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: strokeWidth, height: strokeWidth))
            return
        }

        ctx.setStrokeColor(color)
        ctx.setLineWidth(strokeWidth)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        ctx.beginPath()
        let p0 = CGPoint(x: points[0].x, y: points[0].y)
        ctx.move(to: p0)

        if points.count == 2 {
            ctx.addLine(to: CGPoint(x: points[1].x, y: points[1].y))
        } else {
            // Quadratic midpoint curve smoothing for silky hand-drawn strokes.
            for i in 1..<(points.count - 1) {
                let curr = CGPoint(x: points[i].x, y: points[i].y)
                let next = CGPoint(x: points[i + 1].x, y: points[i + 1].y)
                let mid = CGPoint(x: (curr.x + next.x) * 0.5, y: (curr.y + next.y) * 0.5)
                ctx.addQuadCurve(to: mid, control: curr)
            }
            if let last = points.last {
                ctx.addLine(to: CGPoint(x: last.x, y: last.y))
            }
        }
        ctx.strokePath()
    }

    private static func drawTextElement(
        _ element: AnnotationElement,
        in ctx: CGContext,
        logicalSize: CGSize
    ) {
        guard !element.text.isEmpty else { return }
        let fontSize = CGFloat(max(8.0, min(144.0, element.fontSize)))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let fgColor = cgColor(from: element.color)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = max(2.0, fontSize * 0.14)

        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): fgColor,
            .paragraphStyle: paragraph
        ]
        let attrString = NSAttributedString(string: element.text, attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)

        let rawRect = element.rect.standardized
        let paddingX: CGFloat = element.filled ? 8.0 : 2.0
        let paddingY: CGFloat = element.filled ? 4.0 : 2.0
        let maxW: CGFloat = rawRect.width > 12.0
            ? CGFloat(rawRect.width)
            : max(120.0, logicalSize.width - CGFloat(rawRect.minX) - 8.0)

        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRangeMake(0, attrString.length),
            nil,
            CGSize(width: max(20.0, maxW - paddingX * 2.0), height: .greatestFiniteMagnitude),
            nil
        )

        let boxW = max(CGFloat(rawRect.width), ceil(suggested.width) + paddingX * 2.0)
        let boxH = max(CGFloat(rawRect.height), ceil(suggested.height) + paddingY * 2.0)
        let boxRect = CGRect(x: CGFloat(rawRect.minX), y: CGFloat(rawRect.minY), width: boxW, height: boxH)

        if element.filled {
            let luma = (0.299 * Double(element.color.r) + 0.587 * Double(element.color.g) + 0.114 * Double(element.color.b)) / 255.0
            let bg = luma > 0.6
                ? CGColor(colorSpace: sRGBColorSpace, components: [0.07, 0.15, 0.2, 0.86])
                : CGColor(colorSpace: sRGBColorSpace, components: [1.0, 1.0, 1.0, 0.88])
            if let bg {
                let pillPath = CGPath(roundedRect: boxRect, cornerWidth: 6.0, cornerHeight: 6.0, transform: nil)
                ctx.saveGState()
                ctx.addPath(pillPath)
                ctx.setFillColor(bg)
                ctx.fillPath()
                ctx.restoreGState()
            }
        }

        // Locally unflip inside boxRect so CoreText renders right-side up in both bitmap and flipped NSView contexts.
        ctx.saveGState()
        if !element.filled {
            let luma = (0.299 * Double(element.color.r) + 0.587 * Double(element.color.g) + 0.114 * Double(element.color.b)) / 255.0
            let shadowColor = luma > 0.45
                ? CGColor(colorSpace: sRGBColorSpace, components: [0, 0, 0, 0.55])
                : CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 0.6])
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3.0, color: shadowColor)
        }
        ctx.translateBy(x: boxRect.minX + paddingX, y: boxRect.maxY - paddingY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textMatrix = .identity

        let textDrawRect = CGRect(
            x: 0,
            y: 0,
            width: max(10.0, boxW - paddingX * 2.0),
            height: max(10.0, boxH - paddingY * 2.0)
        )
        let framePath = CGPath(rect: textDrawRect, transform: nil)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, 0), framePath, nil)
        CTFrameDraw(ctFrame, ctx)
        ctx.restoreGState()
    }

    private static func drawStepCounter(_ element: AnnotationElement, in ctx: CGContext) {
        let diameter = CGFloat(max(24.0, element.fontSize * 1.75))
        let radius = diameter * 0.5
        let circleRect = CGRect(
            x: CGFloat(element.startPoint.x) - radius,
            y: CGFloat(element.startPoint.y) - radius,
            width: diameter,
            height: diameter
        )

        // Filled circle with soft shadow and crisp white outer ring.
        ctx.saveGState()
        let shadowColor = CGColor(colorSpace: sRGBColorSpace, components: [0, 0, 0, 0.32])
        ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 4.0, color: shadowColor)
        ctx.setFillColor(cgColor(from: element.color, alphaOverride: 1.0))
        ctx.fillEllipse(in: circleRect)
        ctx.restoreGState()

        ctx.setStrokeColor(CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 0.92]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.92))
        ctx.setLineWidth(1.75)
        ctx.strokeEllipse(in: circleRect.insetBy(dx: 0.75, dy: 0.75))

        // Centered white step number.
        let label = "\(max(1, element.stepNumber))"
        let numFontSize = max(11.0, diameter * (label.count >= 2 ? 0.44 : 0.52))
        let font = NSFont.monospacedDigitSystemFont(ofSize: numFontSize, weight: .bold)
        let white = CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        drawCenteredSingleLine(label, font: font, color: white, inFlippedBox: circleRect, ctx: ctx)
    }

    private static func drawRulerElement(
        _ element: AnnotationElement,
        in ctx: CGContext,
        logicalSize: CGSize
    ) {
        let p1 = CGPoint(x: element.startPoint.x, y: element.startPoint.y)
        let p2 = CGPoint(x: element.endPoint.x, y: element.endPoint.y)
        let dx = p2.x - p1.x
        let dy = p2.y - p1.y
        let length = hypot(dx, dy)
        let lineColor = cgColor(from: element.color, alphaOverride: 1.0)
        let lineW = CGFloat(max(1.25, min(4.0, element.strokeWidth)))

        // Dimension shaft.
        ctx.setStrokeColor(lineColor)
        ctx.setLineWidth(lineW)
        ctx.setLineCap(.butt)
        ctx.beginPath()
        ctx.move(to: p1)
        ctx.addLine(to: p2)
        ctx.strokePath()

        // Perpendicular end ticks.
        let tickHalf: CGFloat = 5.0
        let nx: CGFloat
        let ny: CGFloat
        if length >= 0.5 {
            nx = -dy / length
            ny = dx / length
        } else if element.isHorizontal {
            nx = 0
            ny = 1
        } else {
            nx = 1
            ny = 0
        }

        ctx.beginPath()
        ctx.move(to: CGPoint(x: p1.x - nx * tickHalf, y: p1.y - ny * tickHalf))
        ctx.addLine(to: CGPoint(x: p1.x + nx * tickHalf, y: p1.y + ny * tickHalf))
        ctx.move(to: CGPoint(x: p2.x - nx * tickHalf, y: p2.y - ny * tickHalf))
        ctx.addLine(to: CGPoint(x: p2.x + nx * tickHalf, y: p2.y + ny * tickHalf))
        ctx.strokePath()

        // Pill badge showing measurement text.
        let label = element.text.isEmpty ? "\(Int(length.rounded())) pt" : element.text
        let badgeFontSize = CGFloat(max(10.0, min(18.0, element.fontSize)))
        let font = NSFont.monospacedDigitSystemFont(ofSize: badgeFontSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: label, attributes: attrs))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let pillW = ceil(textW) + 12.0
        let pillH = ceil(ascent + descent) + 6.0

        let midX = (p1.x + p2.x) * 0.5
        let midY = (p1.y + p2.y) * 0.5
        var pillOriginX = midX - pillW * 0.5
        var pillOriginY = midY - pillH * 0.5

        // Offset slightly away from short segments so the dimension line remains visible.
        if abs(dx) >= abs(dy) {
            pillOriginY -= (pillH * 0.5 + 6.0)
        } else {
            pillOriginX += (pillW * 0.5 + 6.0)
        }

        // Clamp badge inside logical canvas bounds.
        if logicalSize.width > pillW + 4 {
            pillOriginX = max(2.0, min(logicalSize.width - pillW - 2.0, pillOriginX))
        }
        if logicalSize.height > pillH + 4 {
            pillOriginY = max(2.0, min(logicalSize.height - pillH - 2.0, pillOriginY))
        }

        let pillRect = CGRect(x: pillOriginX, y: pillOriginY, width: pillW, height: pillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)

        ctx.saveGState()
        ctx.addPath(pillPath)
        ctx.setFillColor(lineColor)
        ctx.fillPath()
        ctx.restoreGState()

        let white = CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        drawCenteredSingleLine(label, font: font, color: white, inFlippedBox: pillRect, ctx: ctx)
    }

    private static func drawCenteredSingleLine(
        _ text: String,
        font: NSFont,
        color: CGColor,
        inFlippedBox box: CGRect,
        ctx: CGContext
    ) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        let attr = NSAttributedString(string: text, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))

        ctx.saveGState()
        ctx.translateBy(x: box.minX, y: box.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textMatrix = .identity

        let originX = (box.width - textW) * 0.5
        let baselineY = (box.height - ascent + descent * 0.35) * 0.5
        ctx.textPosition = CGPoint(x: originX, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - Lanczos Downscaling & Backdrop Beautification

    private static func downscaleLanczos(
        image: CGImage,
        targetWidth: Int,
        targetHeight: Int
    ) -> CGImage? {
        guard targetWidth > 0, targetHeight > 0, image.width > 0, image.height > 0 else {
            return nil
        }

        if image.width <= 16_384, image.height <= 16_384,
           targetWidth <= 16_384, targetHeight <= 16_384,
           let filter = CIFilter(name: "CILanczosScaleTransform") {
            let ciImage = CIImage(cgImage: image)
            let scaleY = Double(targetHeight) / Double(image.height)
            let targetAspect = Double(targetWidth) / Double(targetHeight)
            let sourceAspect = Double(image.width) / Double(image.height)
            let aspectRatio = sourceAspect > 0 ? (targetAspect / sourceAspect) : 1.0

            filter.setValue(ciImage, forKey: kCIInputImageKey)
            filter.setValue(scaleY, forKey: kCIInputScaleKey)
            filter.setValue(aspectRatio, forKey: kCIInputAspectRatioKey)

            if let output = filter.outputImage {
                let targetRect = CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight)
                if let result = ciContext.createCGImage(output, from: targetRect) {
                    return result
                }
            }
        }

        // High-quality CoreGraphics fallback if CoreImage fails.
        guard let ctx = makeBitmapContext(width: targetWidth, height: targetHeight) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return ctx.makeImage()
    }

    private static func applyBackdrop(
        to contentImage: CGImage,
        backdrop: BackdropStyle,
        outputScale: Double
    ) -> CGImage? {
        if let gpuRendered = MetalBackdropRenderer.shared?.render(
            contentImage: contentImage,
            backdrop: backdrop,
            outputScale: outputScale
        ) {
            return gpuRendered
        }

        let safeScale = outputScale > 0 ? outputScale : 1.0
        let paddingPx = max(0, Int((max(0.0, backdrop.padding) * safeScale).rounded()))
        let finalW = contentImage.width + paddingPx * 2
        let finalH = contentImage.height + paddingPx * 2
        guard finalW > 0, finalH > 0,
              let ctx = makeBitmapContext(width: finalW, height: finalH) else {
            return nil
        }

        let canvasRect = CGRect(x: 0, y: 0, width: finalW, height: finalH)

        // 1. Render linear gradient at angleDegrees (CSS convention: 135° = top-left to bottom-right).
        let startColor = cgColor(from: backdrop.startColor, alphaOverride: 1.0)
        let endColor = cgColor(from: backdrop.endColor, alphaOverride: 1.0)
        if let gradient = CGGradient(
            colorsSpace: sRGBColorSpace,
            colors: [startColor, endColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            let radians = (backdrop.angleDegrees - 90.0) * .pi / 180.0
            let dx = cos(radians)
            let dy = -sin(radians) // Invert Y for bottom-left CGContext coordinates.
            let halfDiag = hypot(Double(finalW), Double(finalH)) * 0.5
            let cx = Double(finalW) * 0.5
            let cy = Double(finalH) * 0.5
            let startPt = CGPoint(x: cx - dx * halfDiag, y: cy - dy * halfDiag)
            let endPt = CGPoint(x: cx + dx * halfDiag, y: cy + dy * halfDiag)
            ctx.drawLinearGradient(
                gradient,
                start: startPt,
                end: endPt,
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else {
            ctx.setFillColor(startColor)
            ctx.fill(canvasRect)
        }

        // 2. Content card with rounded corner clip and soft drop shadow.
        let contentRect = CGRect(
            x: paddingPx,
            y: paddingPx,
            width: contentImage.width,
            height: contentImage.height
        )
        let cornerPx = min(
            CGFloat(max(0.0, backdrop.cornerRadius) * safeScale),
            min(contentRect.width, contentRect.height) * 0.5
        )
        let roundedPath = CGPath(
            roundedRect: contentRect,
            cornerWidth: cornerPx,
            cornerHeight: cornerPx,
            transform: nil
        )

        let shadowRadiusPx = CGFloat(max(0.0, backdrop.shadowRadius) * safeScale)
        let shadowAlpha = CGFloat(min(1.0, max(0.0, backdrop.shadowOpacity)))

        ctx.saveGState()
        if shadowRadiusPx > 0.1 && shadowAlpha > 0.005 {
            let shadowColor = CGColor(colorSpace: sRGBColorSpace, components: [0, 0, 0, shadowAlpha])
            ctx.setShadow(
                offset: CGSize(width: 0, height: -shadowRadiusPx * 0.32),
                blur: shadowRadiusPx,
                color: shadowColor
            )
        }
        // Transparency layer casts a clean shadow that respects both rounded clip and any alpha channel.
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        ctx.addPath(roundedPath)
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(contentImage, in: contentRect)
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        // 3. Subtle glass highlight rim around rounded screenshot card.
        if cornerPx > 0.5 {
            ctx.saveGState()
            ctx.addPath(roundedPath)
            ctx.setStrokeColor(CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 0.2]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.2))
            ctx.setLineWidth(max(1.0, CGFloat(safeScale)))
            ctx.strokePath()
            ctx.restoreGState()
        }

        return ctx.makeImage()
    }

    // MARK: - Bitmap Context & Coordinate Conversion Helpers

    private static func makeBitmapContext(width: Int, height: Int) -> CGContext? {
        guard width > 0, height > 0 else { return nil }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: nativeBGRABitmapInfo
        )
    }

    private static func topLeftPixelRect(
        from logicalRect: Rect2D,
        scaleX: CGFloat,
        scaleY: CGFloat,
        maxWidth: Int,
        maxHeight: Int
    ) -> PixelRect {
        let r = logicalRect.standardized
        guard !r.isEmpty else { return .zero }
        let x1 = Int((CGFloat(r.minX) * scaleX).rounded(.down))
        let y1 = Int((CGFloat(r.minY) * scaleY).rounded(.down))
        let x2 = Int((CGFloat(r.maxX) * scaleX).rounded(.up))
        let y2 = Int((CGFloat(r.maxY) * scaleY).rounded(.up))
        return PixelRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
            .clamped(toWidth: maxWidth, height: maxHeight)
    }

    private static func bottomLeftPixelRect(
        from logicalRect: Rect2D,
        pixelH: Int,
        scaleX: CGFloat,
        scaleY: CGFloat,
        maxWidth: Int,
        maxHeight: Int
    ) -> CGRect {
        let r = logicalRect.standardized
        guard !r.isEmpty else { return .zero }
        let x = CGFloat(r.minX) * scaleX
        let w = CGFloat(r.width) * scaleX
        let h = CGFloat(r.height) * scaleY
        let y = CGFloat(pixelH) - (CGFloat(r.minY) + CGFloat(r.height)) * scaleY
        let full = CGRect(x: 0, y: 0, width: maxWidth, height: maxHeight)
        return CGRect(x: x, y: y, width: w, height: h).intersection(full)
    }
}
