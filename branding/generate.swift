#!/usr/bin/env swift
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// VelaShot pure CoreGraphics branding asset generator.
// Renders an iOS 27 / macOS 27 Liquid Glass app icon: luminous sky-to-royal-blue glass squircle,
// sculpted floating porcelain-white crop corner brackets, and layered translucent frosted Liquid Glass
// capture sheets with minimalist editorial UI pills and glossy sparkle highlight,
// plus a bold monochrome menu bar template icon with true-alpha cutouts.

private let fileManager = FileManager.default
private let scriptDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
private let repoRoot = scriptDirectory.deletingLastPathComponent()
private let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

private func outputURL(_ relativePath: String) -> URL {
    repoRoot.appendingPathComponent(relativePath)
}

private func writeAtomic(_ data: Data, to relativePath: String) throws {
    let url = outputURL(relativePath)
    try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
}

private func color(_ hex: String, alpha: CGFloat = 1.0) -> CGColor {
    let s = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    let v = UInt32(s, radix: 16)!
    return CGColor(colorSpace: sRGB, components: [
        CGFloat((v >> 16) & 0xFF) / 255.0,
        CGFloat((v >> 8) & 0xFF) / 255.0,
        CGFloat(v & 0xFF) / 255.0,
        alpha,
    ])!
}

private struct Stop {
    let loc: CGFloat
    let hex: String
    let alpha: CGFloat
    init(_ loc: CGFloat, _ hex: String, alpha: CGFloat = 1.0) {
        self.loc = loc
        self.hex = hex
        self.alpha = alpha
    }
}

private func makeGradient(_ stops: [Stop]) -> CGGradient {
    let colors = stops.map { color($0.hex, alpha: $0.alpha) } as CFArray
    let locs = stops.map { $0.loc }
    return CGGradient(colorsSpace: sRGB, colors: colors, locations: locs)!
}

private func fillLinear(_ ctx: CGContext, path: CGPath, stops: [Stop], start: CGPoint, end: CGPoint) {
    let b = path.boundingBoxOfPath
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    ctx.drawLinearGradient(
        makeGradient(stops),
        start: CGPoint(x: b.minX + start.x * b.width, y: b.minY + start.y * b.height),
        end: CGPoint(x: b.minX + end.x * b.width, y: b.minY + end.y * b.height),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()
}

private func strokeLinear(
    _ ctx: CGContext,
    path: CGPath,
    lineWidth: CGFloat,
    lineCap: CGLineCap = .butt,
    lineJoin: CGLineJoin = .miter,
    stops: [Stop],
    start: CGPoint,
    end: CGPoint
) {
    let b = path.boundingBoxOfPath.insetBy(dx: -lineWidth, dy: -lineWidth)
    ctx.saveGState()
    ctx.setLineWidth(lineWidth)
    ctx.setLineCap(lineCap)
    ctx.setLineJoin(lineJoin)
    ctx.addPath(path)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    ctx.drawLinearGradient(
        makeGradient(stops),
        start: CGPoint(x: b.minX + start.x * b.width, y: b.minY + start.y * b.height),
        end: CGPoint(x: b.minX + end.x * b.width, y: b.minY + end.y * b.height),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()
}

private func makeBitmapContext(size: Int) throws -> CGContext {
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "VelaShotBranding", code: 1)
    }
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    ctx.setShouldAntialias(true)
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    return ctx
}

private func encodePNG(from ctx: CGContext) throws -> Data {
    guard let img = ctx.makeImage() else { throw NSError(domain: "VelaShotBranding", code: 2) }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "VelaShotBranding", code: 3)
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "VelaShotBranding", code: 4) }
    return out as Data
}

private func cornerBracketsPath(rect: CGRect, arm: CGFloat, radius: CGFloat) -> CGPath {
    let p = CGMutablePath()
    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY

    // Top-left
    p.move(to: CGPoint(x: minX, y: minY + arm))
    p.addLine(to: CGPoint(x: minX, y: minY + radius))
    p.addQuadCurve(to: CGPoint(x: minX + radius, y: minY), control: CGPoint(x: minX, y: minY))
    p.addLine(to: CGPoint(x: minX + arm, y: minY))

    // Top-right
    p.move(to: CGPoint(x: maxX - arm, y: minY))
    p.addLine(to: CGPoint(x: maxX - radius, y: minY))
    p.addQuadCurve(to: CGPoint(x: maxX, y: minY + radius), control: CGPoint(x: maxX, y: minY))
    p.addLine(to: CGPoint(x: maxX, y: minY + arm))

    // Bottom-right
    p.move(to: CGPoint(x: maxX, y: maxY - arm))
    p.addLine(to: CGPoint(x: maxX, y: maxY - radius))
    p.addQuadCurve(to: CGPoint(x: maxX - radius, y: maxY), control: CGPoint(x: maxX, y: maxY))
    p.addLine(to: CGPoint(x: maxX - arm, y: maxY))

    // Bottom-left
    p.move(to: CGPoint(x: minX + arm, y: maxY))
    p.addLine(to: CGPoint(x: minX + radius, y: maxY))
    p.addQuadCurve(to: CGPoint(x: minX, y: maxY - radius), control: CGPoint(x: minX, y: maxY))
    p.addLine(to: CGPoint(x: minX, y: maxY - arm))

    return p
}

private func sparkleDiamondPath(center: CGPoint, radius r: CGFloat, waist: CGFloat = 0.36) -> CGPath {
    let p = CGMutablePath()
    let c = r * waist
    p.move(to: CGPoint(x: center.x, y: center.y - r))
    p.addCurve(
        to: CGPoint(x: center.x + r, y: center.y),
        control1: CGPoint(x: center.x, y: center.y - c),
        control2: CGPoint(x: center.x + c, y: center.y)
    )
    p.addCurve(
        to: CGPoint(x: center.x, y: center.y + r),
        control1: CGPoint(x: center.x + c, y: center.y),
        control2: CGPoint(x: center.x, y: center.y + c)
    )
    p.addCurve(
        to: CGPoint(x: center.x - r, y: center.y),
        control1: CGPoint(x: center.x, y: center.y + c),
        control2: CGPoint(x: center.x - c, y: center.y)
    )
    p.addCurve(
        to: CGPoint(x: center.x, y: center.y - r),
        control1: CGPoint(x: center.x - c, y: center.y),
        control2: CGPoint(x: center.x, y: center.y - c)
    )
    p.closeSubpath()
    return p
}

// MARK: - App Icon Renderer (512x512 coordinate space)

private func renderAppIcon(size: Int) throws -> Data {
    let ctx = try makeBitmapContext(size: size)
    let scale = CGFloat(size) / 512.0
    // macOS HIG Dock icon squircle spans ~418/512 (81.6%) of the full canvas.
    let higScale: CGFloat = 418.0 / 452.0
    let effectiveScale = scale * higScale
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: scale, y: -scale)

    ctx.translateBy(x: 256, y: 256)
    ctx.scaleBy(x: higScale, y: higScale)
    ctx.translateBy(x: -256, y: -256)

    // 1. iOS 27 / macOS 27 Liquid Glass Squircle Backdrop
    //    Luminous sky-to-royal-blue gradient (#5BD4FF -> #0A84FF -> #3554F5)
    //    with top-left skylight glow, bottom-right lavender-indigo bounce, and specular glass bevel rim.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -9 * scale), blur: 16 * scale, color: color("#0B1E5C", alpha: 0.27))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    let squircleRect = CGRect(x: 30, y: 30, width: 452, height: 452)
    let squircle = CGPath(roundedRect: squircleRect, cornerWidth: 102, cornerHeight: 102, transform: nil)
    fillLinear(ctx, path: squircle, stops: [
        Stop(0.00, "#5BD4FF"),
        Stop(0.46, "#0A84FF"),
        Stop(1.00, "#3554F5"),
    ], start: CGPoint(x: 0.08, y: 0.02), end: CGPoint(x: 0.92, y: 0.98))

    // Clipped atmospheric lighting & optical Liquid Glass surface refraction
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Soft radial top-left atmospheric glow (#B8F1FF at 32% alpha)
    let topLeftGlow = makeGradient([
        Stop(0.00, "#B8F1FF", alpha: 0.34),
        Stop(0.55, "#74DEFF", alpha: 0.10),
        Stop(1.00, "#0A84FF", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        topLeftGlow,
        startCenter: CGPoint(x: 136, y: 104),
        startRadius: 0,
        endCenter: CGPoint(x: 156, y: 124),
        endRadius: 318,
        options: [.drawsAfterEndLocation]
    )

    // Warm subtle lavender-indigo ambient bounce at bottom-right (#7C6BFF at 22% alpha)
    let bottomRightBounce = makeGradient([
        Stop(0.00, "#7C6BFF", alpha: 0.24),
        Stop(0.58, "#5C60F8", alpha: 0.08),
        Stop(1.00, "#3554F5", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        bottomRightBounce,
        startCenter: CGPoint(x: 404, y: 404),
        startRadius: 0,
        endCenter: CGPoint(x: 386, y: 386),
        endRadius: 256,
        options: [.drawsAfterEndLocation]
    )

    // Subtle seamless Liquid Glass overhead specular bloom (radial fade with zero hard seam)
    let overheadBloom = makeGradient([
        Stop(0.00, "#FFFFFF", alpha: 0.24),
        Stop(0.45, "#D9F6FF", alpha: 0.08),
        Stop(1.00, "#5BD4FF", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        overheadBloom,
        startCenter: CGPoint(x: 244, y: 24),
        startRadius: 0,
        endCenter: CGPoint(x: 256, y: 42),
        endRadius: 235,
        options: [.drawsAfterEndLocation]
    )

    ctx.restoreGState()

    // Crisp iOS 27 Liquid Glass outer specular bevel rim (1.5pt @2x = 3.0px at 512)
    let outerRim = CGPath(roundedRect: squircleRect.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 100.5, cornerHeight: 100.5, transform: nil)
    strokeLinear(ctx, path: outerRim, lineWidth: 3.0, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.68),
        Stop(0.32, "#FFFFFF", alpha: 0.24),
        Stop(0.54, "#FFFFFF", alpha: 0.12),
        Stop(1.00, "#BCE6FF", alpha: 0.38),
    ], start: CGPoint(x: 0.06, y: 0.0), end: CGPoint(x: 0.94, y: 1.0))

    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // 2. Sculpted Floating Porcelain-White Crop Corner Brackets
    //    Embracing the outer corners of the glass stack with generous airy spacing,
    //    soft drop shadow, top-edge Liquid Glass specular gloss, and subtle sky-blue underside bounce.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * effectiveScale), blur: 16 * effectiveScale, color: color("#0A2472", alpha: 0.28))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    let bracketsRect = CGRect(x: 84, y: 96, width: 344, height: 320)
    let brackets = cornerBracketsPath(rect: bracketsRect, arm: 58, radius: 27)
    let bracketLineWidth: CGFloat = 16.5

    strokeLinear(
        ctx,
        path: brackets,
        lineWidth: bracketLineWidth,
        lineCap: .round,
        lineJoin: .round,
        stops: [
            Stop(0.00, "#FFFFFF", alpha: 0.98),
            Stop(0.55, "#F2F8FF", alpha: 0.95),
            Stop(1.00, "#DCEBFF", alpha: 0.91),
        ],
        start: CGPoint(x: 0.0, y: 0.0),
        end: CGPoint(x: 1.0, y: 1.0)
    )

    // Delicate top-edge specular gloss catchlight & subtle blue underside reflection clipped inside brackets
    ctx.saveGState()
    ctx.setLineWidth(bracketLineWidth)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addPath(brackets)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    ctx.saveGState()
    ctx.translateBy(x: -1.4, y: -3.4)
    ctx.setLineWidth(5.8)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(color("#FFFFFF", alpha: 0.68))
    ctx.addPath(brackets)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.translateBy(x: 1.2, y: 4.2)
    ctx.setLineWidth(4.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.setStrokeColor(color("#6CB5FF", alpha: 0.22))
    ctx.addPath(brackets)
    ctx.strokePath()
    ctx.restoreGState()
    ctx.restoreGState()

    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // 3. Back Floating Glass Layer (Scrolling Long-Page + Floating Pin)
    //    Sleek rounded frosted glass card (220x170, r=31) shifted down-right and tilted 6 deg.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * effectiveScale), blur: 22 * effectiveScale, color: color("#0B206D", alpha: 0.23))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    ctx.saveGState()
    ctx.translateBy(x: 271, y: 268)
    ctx.rotate(by: 6.0 * .pi / 180.0)

    let backRect = CGRect(x: -110, y: -85, width: 220, height: 170)
    let backCard = CGPath(roundedRect: backRect, cornerWidth: 31, cornerHeight: 31, transform: nil)
    fillLinear(ctx, path: backCard, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.28),
        Stop(0.55, "#E9F5FF", alpha: 0.20),
        Stop(1.00, "#DCEEFF", alpha: 0.14),
    ], start: CGPoint(x: 0.05, y: 0.0), end: CGPoint(x: 0.95, y: 1.0))

    // Subtle frosted luminous refraction glow along the exposed right/bottom glass lip
    ctx.saveGState()
    ctx.addPath(backCard)
    ctx.clip()
    let backLipSheen = makeGradient([
        Stop(0.00, "#FFFFFF", alpha: 0.24),
        Stop(0.60, "#E0F2FF", alpha: 0.07),
        Stop(1.00, "#DCEEFF", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        backLipSheen,
        startCenter: CGPoint(x: 88, y: 58),
        startRadius: 0,
        endCenter: CGPoint(x: 74, y: 46),
        endRadius: 128,
        options: [.drawsAfterEndLocation]
    )
    ctx.restoreGState()

    // Crisp specular white rim on back glass sheet
    let backRim = CGPath(roundedRect: backRect.insetBy(dx: 1.4, dy: 1.4), cornerWidth: 29.6, cornerHeight: 29.6, transform: nil)
    strokeLinear(ctx, path: backRim, lineWidth: 2.8, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.58),
        Stop(0.48, "#FFFFFF", alpha: 0.30),
        Stop(1.00, "#D8EEFF", alpha: 0.50),
    ], start: CGPoint(x: 0.0, y: 0.0), end: CGPoint(x: 1.0, y: 1.0))

    ctx.restoreGState()
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // 4. Front Hero Frosted Liquid Glass Capture Card
    //    Pristine radiant rounded frosted-glass sheet (234x182, r=34), centered slightly up-left,
    //    porcelain-ice gradient, top specular crescent reflection sheen, delicate inner rim,
    //    minimalist editorial UI pills, and glossy Liquid Glass sparkle diamond.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -15 * effectiveScale), blur: 30 * effectiveScale, color: color("#09216E", alpha: 0.33))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)

    let frontRect = CGRect(x: 125, y: 151, width: 234, height: 182)
    let frontCard = CGPath(roundedRect: frontRect, cornerWidth: 34, cornerHeight: 34, transform: nil)

    // Translucent porcelain-ice glass body (#FFFFFF 94% -> #EBF4FF 82%)
    fillLinear(ctx, path: frontCard, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.94),
        Stop(0.55, "#F6FAFF", alpha: 0.89),
        Stop(1.00, "#EBF4FF", alpha: 0.82),
    ], start: CGPoint(x: 0.06, y: 0.0), end: CGPoint(x: 0.94, y: 1.0))

    // Clipped internal Liquid Glass optics & minimalist editorial screenshot content
    ctx.saveGState()
    ctx.addPath(frontCard)
    ctx.clip()

    // Soft sky-blue chromatic refraction bounce inside the lower-right glass corner
    let cardRefraction = makeGradient([
        Stop(0.00, "#8EC6FF", alpha: 0.17),
        Stop(0.65, "#C8E3FF", alpha: 0.05),
        Stop(1.00, "#EBF4FF", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        cardRefraction,
        startCenter: CGPoint(x: 352, y: 324),
        startRadius: 0,
        endCenter: CGPoint(x: 338, y: 312),
        endRadius: 144,
        options: [.drawsAfterEndLocation]
    )

    // Crisp seamless top specular crescent reflection sheen (#FFFFFF 65% fade to 0%)
    let topCrescentGlow = makeGradient([
        Stop(0.00, "#FFFFFF", alpha: 0.65),
        Stop(0.55, "#FFFFFF", alpha: 0.18),
        Stop(1.00, "#FFFFFF", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        topCrescentGlow,
        startCenter: CGPoint(x: 242, y: 132),
        startRadius: 10,
        endCenter: CGPoint(x: 242, y: 146),
        endRadius: 148,
        options: [.drawsAfterEndLocation]
    )

    // 4a. Minimalist Editorial / Screenshot UI Content Pills
    // Top sky-blue accent pill bar (#0A84FF at 82-86%)
    let accentBarRect = CGRect(x: 155, y: 192, width: 100, height: 22)
    let accentBar = CGPath(roundedRect: accentBarRect, cornerWidth: 11, cornerHeight: 11, transform: nil)
    fillLinear(ctx, path: accentBar, stops: [
        Stop(0.00, "#29BCFF", alpha: 0.88),
        Stop(0.52, "#0A84FF", alpha: 0.85),
        Stop(1.00, "#1F68FF", alpha: 0.82),
    ], start: CGPoint(x: 0.0, y: 0.0), end: CGPoint(x: 1.0, y: 1.0))

    // Subtle Liquid Glass top-edge gloss on accent pill
    ctx.saveGState()
    ctx.addPath(accentBar)
    ctx.clip()
    let accentGloss = CGPath(rect: CGRect(x: accentBarRect.minX, y: accentBarRect.minY, width: accentBarRect.width, height: 10.5), transform: nil)
    fillLinear(ctx, path: accentGloss, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.44),
        Stop(1.00, "#FFFFFF", alpha: 0.00),
    ], start: CGPoint(x: 0.5, y: 0.0), end: CGPoint(x: 0.5, y: 1.0))
    ctx.restoreGState()

    // Middle crisp ice-blue skeleton bar (#8BB9FF)
    let midBarRect = CGRect(x: 155, y: 236, width: 172, height: 17)
    let midBar = CGPath(roundedRect: midBarRect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
    fillLinear(ctx, path: midBar, stops: [
        Stop(0.00, "#70ACFF", alpha: 0.78),
        Stop(1.00, "#8EC0FF", alpha: 0.68),
    ], start: CGPoint(x: 0.0, y: 0.5), end: CGPoint(x: 1.0, y: 0.5))

    // Bottom crisp light-ice skeleton bar (#B4D4FF)
    let bottomBarRect = CGRect(x: 155, y: 270, width: 122, height: 17)
    let bottomBar = CGPath(roundedRect: bottomBarRect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
    fillLinear(ctx, path: bottomBar, stops: [
        Stop(0.00, "#97C5FF", alpha: 0.72),
        Stop(1.00, "#B4D4FF", alpha: 0.62),
    ], start: CGPoint(x: 0.0, y: 0.5), end: CGPoint(x: 1.0, y: 0.5))

    // 4b. Crisp Minimal Glossy Liquid Glass Sparkle Diamond in Top-Right of Card
    let sparkleCenter = CGPoint(x: 311, y: 201)

    // Soft sky-cyan optical aura behind the sparkle
    let sparkleHalo = makeGradient([
        Stop(0.00, "#38C8FF", alpha: 0.32),
        Stop(0.60, "#0A84FF", alpha: 0.10),
        Stop(1.00, "#0A84FF", alpha: 0.00),
    ])
    ctx.drawRadialGradient(
        sparkleHalo,
        startCenter: sparkleCenter,
        startRadius: 0,
        endCenter: sparkleCenter,
        endRadius: 36,
        options: [.drawsAfterEndLocation]
    )

    let primarySparkle = sparkleDiamondPath(center: sparkleCenter, radius: 22, waist: 0.34)
    fillLinear(ctx, path: primarySparkle, stops: [
        Stop(0.00, "#46D6FF", alpha: 0.98),
        Stop(0.50, "#0A84FF", alpha: 0.95),
        Stop(1.00, "#435BFF", alpha: 0.94),
    ], start: CGPoint(x: 0.15, y: 0.0), end: CGPoint(x: 0.85, y: 1.0))

    // Tiny specular highlight core inside the sparkle jewel
    let sparkleCore = sparkleDiamondPath(center: CGPoint(x: sparkleCenter.x - 1.2, y: sparkleCenter.y - 1.5), radius: 9.0, waist: 0.38)
    fillLinear(ctx, path: sparkleCore, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.90),
        Stop(1.00, "#B8F1FF", alpha: 0.16),
    ], start: CGPoint(x: 0.0, y: 0.0), end: CGPoint(x: 1.0, y: 1.0))

    // Delicate companion micro-sparkle accent for extra optical glint
    let microSparkle = sparkleDiamondPath(center: CGPoint(x: 333, y: 179), radius: 7.2, waist: 0.36)
    ctx.setFillColor(color("#2BC4FF", alpha: 0.82))
    ctx.addPath(microSparkle)
    ctx.fillPath()

    ctx.restoreGState()

    // Delicate inner specular rim on Front Hero Glass Card (#FFFFFF 85%+)
    let frontRim = CGPath(roundedRect: frontRect.insetBy(dx: 1.4, dy: 1.4), cornerWidth: 32.6, cornerHeight: 32.6, transform: nil)
    strokeLinear(ctx, path: frontRim, lineWidth: 2.8, stops: [
        Stop(0.00, "#FFFFFF", alpha: 0.95),
        Stop(0.45, "#FFFFFF", alpha: 0.65),
        Stop(1.00, "#C7E3FF", alpha: 0.80),
    ], start: CGPoint(x: 0.05, y: 0.0), end: CGPoint(x: 0.95, y: 1.0))

    ctx.endTransparencyLayer()
    ctx.restoreGState()

    return try encodePNG(from: ctx)
}

// MARK: - Monochrome Menu Bar Template Icon (320x320 coordinate space -> true alpha cutouts)

private func renderTrayTemplateIcon(size: Int) throws -> Data {
    let ctx = try makeBitmapContext(size: size)
    let scale = CGFloat(size) / 320.0
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: scale, y: -scale)

    ctx.setFillColor(color("#000000"))
    ctx.setStrokeColor(color("#000000"))

    // 1. Minimalist Crisp Rounded 4-Corner Capture Brackets (~5.85px at 72x72)
    let brackets = cornerBracketsPath(
        rect: CGRect(x: 34, y: 34, width: 252, height: 252),
        arm: 68,
        radius: 28
    )
    ctx.setLineWidth(26)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addPath(brackets)
    ctx.strokePath()

    // 2. Front Floating Rounded Capture Card with True-Alpha Interior Cutout (even-odd)
    let frontOuter = CGRect(x: 74, y: 84, width: 132, height: 112)
    let frontInner = frontOuter.insetBy(dx: 24, dy: 24)
    let frontCard = CGMutablePath()
    frontCard.addPath(CGPath(roundedRect: frontOuter, cornerWidth: 24, cornerHeight: 24, transform: nil))
    frontCard.addPath(CGPath(roundedRect: frontInner, cornerWidth: 8, cornerHeight: 8, transform: nil))
    ctx.addPath(frontCard)
    ctx.fillPath(using: .evenOdd)

    // 3. Back Layered Floating Sheet L-Rim with Crisp True-Alpha Separation Gap
    let backSheet = CGMutablePath()
    let rightX: CGFloat = 234
    let bottomY: CGFloat = 224
    let cornerR: CGFloat = 24
    backSheet.move(to: CGPoint(x: rightX, y: 124))
    backSheet.addLine(to: CGPoint(x: rightX, y: bottomY - cornerR))
    backSheet.addQuadCurve(to: CGPoint(x: rightX - cornerR, y: bottomY), control: CGPoint(x: rightX, y: bottomY))
    backSheet.addLine(to: CGPoint(x: 116, y: bottomY))

    ctx.setLineWidth(24)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.addPath(backSheet)
    ctx.strokePath()

    return try encodePNG(from: ctx)
}

// MARK: - Validation Helpers

private func validatePNG(at relativePath: String, expectedSize: Int, requireAlpha: Bool) {
    let url = outputURL(relativePath)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
        preconditionFailure("Unable to inspect PNG at \(relativePath)")
    }
    precondition(props[kCGImagePropertyPixelWidth] as? Int == expectedSize && props[kCGImagePropertyPixelHeight] as? Int == expectedSize)
    if requireAlpha {
        precondition(props[kCGImagePropertyHasAlpha] as? Bool == true)
    }
}

private func validateTrayTemplate(at relativePath: String, size: Int) {
    let url = outputURL(relativePath)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        preconditionFailure("Unable to decode tray PNG at \(relativePath)")
    }
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    let ctx = CGContext(
        data: &pixels,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))

    var opaque = 0
    for i in stride(from: 0, to: pixels.count, by: 4) {
        if pixels[i + 3] > 0 {
            opaque += 1
            precondition(pixels[i] == 0 && pixels[i + 1] == 0 && pixels[i + 2] == 0, "Tray icon must be pure black monochrome")
        }
    }
    precondition(opaque > 0)

    func alphaAt(canvasX: CGFloat, canvasY: CGFloat) -> UInt8 {
        let px = min(size - 1, max(0, Int((canvasX / 320.0 * CGFloat(size)).rounded())))
        let py = min(size - 1, max(0, Int((canvasY / 320.0 * CGFloat(size)).rounded())))
        return pixels[(py * size + px) * 4 + 3]
    }
    precondition(alphaAt(canvasX: 140, canvasY: 140) == 0, "Front capture card interior cutout must be transparent")
    precondition(alphaAt(canvasX: 140, canvasY: 96) == 255, "Front capture card top rim must be opaque black")
    precondition(alphaAt(canvasX: 214, canvasY: 160) == 0, "Gap between front and back layered sheets must be transparent")
    precondition(alphaAt(canvasX: 234, canvasY: 160) == 255, "Back layered floating sheet must be opaque black")
    precondition(alphaAt(canvasX: 140, canvasY: 66) == 0, "Gap between top brackets and capture card must be transparent")
    precondition(alphaAt(canvasX: 34, canvasY: 80) == 255, "Top-left capture bracket must be opaque black")
    precondition(alphaAt(canvasX: 4, canvasY: 4) == 0, "Outer margin must be transparent")
}

// MARK: - Execution

let markRelativePath = "Sources/VelaShot/Resources/VelaShotMark.png"
let trayRelativePath = "Sources/VelaShot/Resources/VelaShotTray.png"
let icnsRelativePath = "Sources/VelaShot/Resources/VelaShot.icns"

try writeAtomic(renderAppIcon(size: 512), to: markRelativePath)
try writeAtomic(renderTrayTemplateIcon(size: 72), to: trayRelativePath)

let tempRoot = fileManager.temporaryDirectory.appendingPathComponent("velashot-branding-\(UUID().uuidString)")
let iconsetURL = tempRoot.appendingPathComponent("VelaShot.iconset")
try fileManager.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
defer { try? fileManager.removeItem(at: tempRoot) }

for baseSize in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        try renderAppIcon(size: baseSize * scale).write(
            to: iconsetURL.appendingPathComponent("icon_\(baseSize)x\(baseSize)\(suffix).png"),
            options: .atomic
        )
    }
}

let icnsURL = outputURL(icnsRelativePath)
try fileManager.createDirectory(at: icnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try iconutil.run()
iconutil.waitUntilExit()
precondition(iconutil.terminationStatus == 0, "iconutil failed")

validatePNG(at: markRelativePath, expectedSize: 512, requireAlpha: true)
validatePNG(at: trayRelativePath, expectedSize: 72, requireAlpha: true)
validateTrayTemplate(at: trayRelativePath, size: 72)

let icnsData = try Data(contentsOf: icnsURL)
precondition(icnsData.prefix(4) == Data("icns".utf8))
print("VelaShot CoreGraphics branding assets generated and verified:")
print("  - \(markRelativePath) (512x512, HIG 418/512 squircle)")
print("  - \(trayRelativePath) (72x72 monochrome template, exact 4x/2x for 18pt)")
print("  - \(icnsRelativePath) (\(icnsData.count) bytes)")
