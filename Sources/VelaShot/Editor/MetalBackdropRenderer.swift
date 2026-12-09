import CoreGraphics
import Foundation
import Metal
import VelaShotCore

/// Single-pass analytical Metal compute renderer for Backdrop beautification
/// (linear gradient, analytical Gaussian rounded-rectangle drop shadow, anti-aliased SDF rounded clip,
/// premultiplied BGRA compositing, and subtle glass highlight rim).
///
/// Uses 1D linear `MTLBuffer` addressing over Apple Silicon Unified Memory (`.storageModeShared`),
/// bypassing Metal's 16,384 px 2D texture limit to support ultra-tall scrolling screenshots up to 60,000+ px
/// with zero GPU-to-CPU output copy.
internal final class MetalBackdropRenderer: @unchecked Sendable {
    /// Lazily initialized shared GPU renderer; `nil` when Metal device or pipeline compilation is unavailable,
    /// allowing `AnnotationCanvasRenderer` to fall back seamlessly to CoreGraphics.
    static let shared: MetalBackdropRenderer? = MetalBackdropRenderer()

    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let nativeBGRABitmapInfo = CGBitmapInfo(
        rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )

    private struct BackdropUniforms {
        var finalW: UInt32
        var finalH: UInt32
        var srcW: UInt32
        var srcH: UInt32
        var srcStridePixels: UInt32
        var paddingPx: UInt32
        var srcOpaque: UInt32
        var drawRim: UInt32

        var startR: Float
        var startG: Float
        var startB: Float
        var endR: Float

        var endG: Float
        var endB: Float
        var gradDirX: Float
        var gradDirY: Float

        var invTwoHalfDiag: Float
        var cornerPx: Float
        var shadowSigma: Float
        var shadowOffsetY: Float

        var shadowAlpha: Float
        var rimWidth: Float
        var pad0: Float = 0
        var pad1: Float = 0
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let threadgroupWidth: Int
    private let threadgroupHeight: Int

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return nil
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.mslSource, options: nil)
        } catch {
            return nil
        }

        guard let function = library.makeFunction(name: "renderBackdropBGRA") else {
            return nil
        }

        let pipeline: MTLComputePipelineState
        do {
            pipeline = try device.makeComputePipelineState(function: function)
        } catch {
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
        self.pipeline = pipeline

        let maxThreads = max(1, pipeline.maxTotalThreadsPerThreadgroup)
        let tgW = min(16, maxThreads)
        let tgH = max(1, min(16, maxThreads / tgW))
        self.threadgroupWidth = tgW
        self.threadgroupHeight = tgH
    }

    /// Renders `backdrop` behind `contentImage` in a single GPU compute pass.
    /// Returns `nil` on overflow, unsupported buffer sizes, or GPU error so caller can fall back to CoreGraphics.
    func render(
        contentImage: CGImage,
        backdrop: BackdropStyle,
        outputScale: Double
    ) -> CGImage? {
        let srcW = contentImage.width
        let srcH = contentImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let safeScale = (outputScale.isFinite && outputScale > 0) ? outputScale : 1.0
        let rawPadding = max(0.0, backdrop.padding.isFinite ? backdrop.padding : 0.0) * safeScale
        guard rawPadding.isFinite, rawPadding <= Double(Int.max / 4) else { return nil }
        let paddingPx = max(0, Int(rawPadding.rounded()))

        let (doublePad, padOverflow) = paddingPx.multipliedReportingOverflow(by: 2)
        guard !padOverflow else { return nil }
        let (finalW, wOverflow) = srcW.addingReportingOverflow(doublePad)
        let (finalH, hOverflow) = srcH.addingReportingOverflow(doublePad)
        guard !wOverflow, !hOverflow, finalW > 0, finalH > 0 else { return nil }

        // Ensure dimensions fit comfortably in UInt32 uniforms and Metal maxBufferLength.
        guard finalW <= Int(UInt32.max), finalH <= Int(UInt32.max) else { return nil }

        let (outBytesPerRow, rowOverflow) = finalW.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (outByteCount, outSizeOverflow) = outBytesPerRow.multipliedReportingOverflow(by: finalH)
        guard !outSizeOverflow, outByteCount > 0 else { return nil }

        let maxBufferLen = device.maxBufferLength
        guard outByteCount <= maxBufferLen else { return nil }

        // Prepare source MTLBuffer (zero-copy / direct memcpy when native sRGB BGRA8, else direct CGContext draw into MTLBuffer).
        guard let preparedInput = makeInputBuffer(from: contentImage, srcW: srcW, srcH: srcH, maxBufferLength: maxBufferLen) else {
            return nil
        }

        guard let outBuffer = device.makeBuffer(length: outByteCount, options: .storageModeShared),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return nil
        }

        // Compute gradient direction in top-left pixel space (+X right, +Y down) matching CPU `applyBackdrop`.
        let angle = backdrop.angleDegrees.isFinite ? backdrop.angleDegrees : 135.0
        let radians = (angle - 90.0) * .pi / 180.0
        let gradDirX = Float(cos(radians))
        let gradDirY = Float(sin(radians)) // Top-left +Y downward matches CG bottom-left `-sin(radians)`
        let halfDiag = hypot(Double(finalW), Double(finalH)) * 0.5
        let invTwoHalfDiag: Float = halfDiag > 1e-6 ? Float(1.0 / (2.0 * halfDiag)) : 0.0

        let rawCorner = max(0.0, backdrop.cornerRadius.isFinite ? backdrop.cornerRadius : 0.0) * safeScale
        let maxCorner = Double(min(srcW, srcH)) * 0.5
        let cornerPx = Float(min(rawCorner, maxCorner))

        let rawShadowRadius = max(0.0, backdrop.shadowRadius.isFinite ? backdrop.shadowRadius : 0.0) * safeScale
        let rawShadowOpacity = min(1.0, max(0.0, backdrop.shadowOpacity.isFinite ? backdrop.shadowOpacity : 0.0))
        let hasShadow = rawShadowRadius > 0.1 && rawShadowOpacity > 0.005
        // CoreGraphics `setShadow(blur: B)` uses Gaussian sigma ≈ B * 0.5; offset `(0, -B * 0.32)` in CG bottom-left = `+B * 0.32` downward.
        let shadowSigma: Float = hasShadow ? Float(rawShadowRadius * 0.5) : 0.0
        let shadowOffsetY: Float = hasShadow ? Float(rawShadowRadius * 0.32) : 0.0
        let shadowAlpha: Float = hasShadow ? Float(rawShadowOpacity) : 0.0

        let drawRim: UInt32 = cornerPx > 0.5 ? 1 : 0
        let rimWidth = Float(max(1.0, safeScale))

        var uniforms = BackdropUniforms(
            finalW: UInt32(finalW),
            finalH: UInt32(finalH),
            srcW: UInt32(srcW),
            srcH: UInt32(srcH),
            srcStridePixels: UInt32(preparedInput.stridePixels),
            paddingPx: UInt32(paddingPx),
            srcOpaque: preparedInput.isOpaque ? 1 : 0,
            drawRim: drawRim,
            startR: Float(backdrop.startColor.r) / 255.0,
            startG: Float(backdrop.startColor.g) / 255.0,
            startB: Float(backdrop.startColor.b) / 255.0,
            endR: Float(backdrop.endColor.r) / 255.0,
            endG: Float(backdrop.endColor.g) / 255.0,
            endB: Float(backdrop.endColor.b) / 255.0,
            gradDirX: gradDirX,
            gradDirY: gradDirY,
            invTwoHalfDiag: invTwoHalfDiag,
            cornerPx: cornerPx,
            shadowSigma: shadowSigma,
            shadowOffsetY: shadowOffsetY,
            shadowAlpha: shadowAlpha,
            rimWidth: rimWidth
        )

        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(preparedInput.buffer, offset: 0, index: 0)
        encoder.setBuffer(outBuffer, offset: 0, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<BackdropUniforms>.stride, index: 2)

        let gridW = (finalW + threadgroupWidth - 1) / threadgroupWidth
        let gridH = (finalH + threadgroupHeight - 1) / threadgroupHeight
        encoder.dispatchThreadgroups(
            MTLSize(width: gridW, height: gridH, depth: 1),
            threadsPerThreadgroup: MTLSize(width: threadgroupWidth, height: threadgroupHeight, depth: 1)
        )
        encoder.endEncoding()

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()

        // Keep any zero-copy CFData backing alive until the GPU finishes reading `preparedInput.buffer`.
        withExtendedLifetime(preparedInput.retainedOwner) {}

        guard commandBuffer.status == .completed else {
            return nil
        }

        // Zero-copy output CGImage backed directly by `outBuffer` (.storageModeShared) until CoreGraphics releases it.
        let retainedBuffer = Unmanaged.passRetained(outBuffer as AnyObject).toOpaque()
        guard let provider = CGDataProvider(
            dataInfo: retainedBuffer,
            data: outBuffer.contents(),
            size: outByteCount,
            releaseData: { info, _, _ in
                guard let info else { return }
                Unmanaged<AnyObject>.fromOpaque(info).release()
            }
        ) else {
            Unmanaged<AnyObject>.fromOpaque(retainedBuffer).release()
            return nil
        }

        return CGImage(
            width: finalW,
            height: finalH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: outBytesPerRow,
            space: Self.sRGBColorSpace,
            bitmapInfo: Self.nativeBGRABitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Input Buffer Preparation

    private struct PreparedInput {
        let buffer: MTLBuffer
        let stridePixels: Int
        let isOpaque: Bool
        let retainedOwner: AnyObject?
    }

    private func makeInputBuffer(
        from image: CGImage,
        srcW: Int,
        srcH: Int,
        maxBufferLength: Int
    ) -> PreparedInput? {
        let alphaInfo = image.alphaInfo
        let isNativeBGRA8 =
            image.bitsPerComponent == 8 &&
            image.bitsPerPixel == 32 &&
            image.byteOrderInfo == .order32Little &&
            (alphaInfo == .premultipliedFirst || alphaInfo == .noneSkipFirst) &&
            image.colorSpace?.name == CGColorSpace.sRGB

        if isNativeBGRA8,
           image.bytesPerRow >= srcW * 4,
           image.bytesPerRow % 4 == 0,
           let cfData = image.dataProvider?.data,
           let rawPtr = CFDataGetBytePtr(cfData) {
            let srcBytesPerRow = image.bytesPerRow
            let (neededBytes, neededOverflow) = srcBytesPerRow.multipliedReportingOverflow(by: srcH)
            let dataLen = CFDataGetLength(cfData)
            let stridePixels = srcBytesPerRow / 4
            if !neededOverflow, neededBytes > 0, dataLen >= neededBytes, stridePixels > 0, stridePixels <= Int(UInt32.max) {
                let isOpaque = (alphaInfo == .noneSkipFirst)

                // Zero-copy path when pointer & backing length satisfy Metal page-alignment constraints.
                let pageSize = Int(getpagesize())
                let alignedLen = (neededBytes + pageSize - 1) & ~(pageSize - 1)
                if pageSize > 0,
                   Int(bitPattern: rawPtr) % pageSize == 0,
                   alignedLen > 0,
                   dataLen >= alignedLen,
                   alignedLen <= maxBufferLength,
                   let noCopyBuffer = device.makeBuffer(
                       bytesNoCopy: UnsafeMutableRawPointer(mutating: rawPtr),
                       length: alignedLen,
                       options: .storageModeShared,
                       deallocator: nil
                   ) {
                    return PreparedInput(
                        buffer: noCopyBuffer,
                        stridePixels: stridePixels,
                        isOpaque: isOpaque,
                        retainedOwner: cfData as AnyObject
                    )
                }

                // Single contiguous memcpy into Unified Memory shared buffer when already native BGRA8.
                if neededBytes <= maxBufferLength,
                   let copiedBuffer = device.makeBuffer(
                       bytes: rawPtr,
                       length: neededBytes,
                       options: .storageModeShared
                   ) {
                    return PreparedInput(
                        buffer: copiedBuffer,
                        stridePixels: stridePixels,
                        isOpaque: isOpaque,
                        retainedOwner: nil
                    )
                }
            }
        }

        // General path (Display P3, RGBA8, 16-bit HDR, grayscale, etc.): draw directly into an MTLBuffer-backed CGContext.
        let (tightBytesPerRow, rowOverflow) = srcW.multipliedReportingOverflow(by: 4)
        guard !rowOverflow else { return nil }
        let (tightByteCount, sizeOverflow) = tightBytesPerRow.multipliedReportingOverflow(by: srcH)
        guard !sizeOverflow, tightByteCount > 0, tightByteCount <= maxBufferLength else { return nil }

        guard let srcBuffer = device.makeBuffer(length: tightByteCount, options: .storageModeShared),
              let ctx = CGContext(
                  data: srcBuffer.contents(),
                  width: srcW,
                  height: srcH,
                  bitsPerComponent: 8,
                  bytesPerRow: tightBytesPerRow,
                  space: Self.sRGBColorSpace,
                  bitmapInfo: Self.nativeBGRABitmapInfo.rawValue
              ) else {
            return nil
        }

        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: srcW, height: srcH))

        return PreparedInput(
            buffer: srcBuffer,
            stridePixels: srcW,
            isOpaque: false,
            retainedOwner: nil
        )
    }

    // MARK: - Embedded Metal Shading Language Kernel

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct BackdropUniforms {
        uint32_t finalW;
        uint32_t finalH;
        uint32_t srcW;
        uint32_t srcH;
        uint32_t srcStridePixels;
        uint32_t paddingPx;
        uint32_t srcOpaque;
        uint32_t drawRim;

        float startR;
        float startG;
        float startB;
        float endR;

        float endG;
        float endB;
        float gradDirX;
        float gradDirY;

        float invTwoHalfDiag;
        float cornerPx;
        float shadowSigma;
        float shadowOffsetY;

        float shadowAlpha;
        float rimWidth;
        float pad0;
        float pad1;
    };

    inline float fast_erf(float x) {
        float a = fabs(x);
        if (a >= 6.0f) {
            return x < 0.0f ? -1.0f : 1.0f;
        }
        // Abramowitz & Stegun 7.1.26 (max error < 1.5e-7)
        float t = 1.0f / (1.0f + 0.3275911f * a);
        float poly = t * (0.254829592f + t * (-0.284496736f + t * (1.421413741f + t * (-1.453152027f + t * 1.061405429f))));
        float y = 1.0f - poly * exp(-a * a);
        return x < 0.0f ? -y : y;
    }

    inline float gaussianBox1D(float x, float halfW, float invSqrt2Sigma) {
        return 0.5f * (fast_erf((x + halfW) * invSqrt2Sigma) - fast_erf((x - halfW) * invSqrt2Sigma));
    }

    inline float integrateRoundedCap(
        float px,
        float py,
        float hx,
        float hy,
        float r,
        float capLo,
        float capHi,
        float invSqrt2Sigma,
        float cutoff
    ) {
        float lo = max(capLo, py - cutoff);
        float hi = min(capHi, py + cutoff);
        if (hi <= lo) {
            return 0.0f;
        }
        constexpr int kSteps = 6;
        float step = (hi - lo) / float(kSteps);
        float straightHalfW = hx - r;
        float straightHalfH = hy - r;
        float r2 = r * r;

        float prevErf = fast_erf((lo - py) * invSqrt2Sigma);
        float sum = 0.0f;
        for (int i = 0; i < kSteps; ++i) {
            float y0 = lo + float(i) * step;
            float y1 = (i == kSteps - 1) ? hi : (y0 + step);
            float nextErf = fast_erf((y1 - py) * invSqrt2Sigma);
            float wy = 0.5f * (nextErf - prevErf);
            prevErf = nextErf;

            float ym = 0.5f * (y0 + y1);
            float dy = max(0.0f, fabs(ym) - straightHalfH);
            float sliceHalfW = straightHalfW + sqrt(max(0.0f, r2 - dy * dy));
            sum += wy * gaussianBox1D(px, sliceHalfW, invSqrt2Sigma);
        }
        return sum;
    }

    inline float roundedBoxShadow(float px, float py, float hx, float hy, float r, float sigma) {
        float cutoff = 4.0f * sigma;
        if (fabs(px) > hx + cutoff || fabs(py) > hy + cutoff) {
            return 0.0f;
        }
        float invSqrt2Sigma = 0.7071067811865475f / sigma;

        if (r <= 0.5f ||
            fabs(px) <= (hx - r) - cutoff ||
            (py >= -(hy - r) + cutoff && py <= (hy - r) - cutoff)) {
            return clamp(gaussianBox1D(px, hx, invSqrt2Sigma) * gaussianBox1D(py, hy, invSqrt2Sigma), 0.0f, 1.0f);
        }

        float straightHalfH = max(0.0f, hy - r);
        float acc = 0.0f;
        if (straightHalfH > 0.0f) {
            acc += gaussianBox1D(px, hx, invSqrt2Sigma) * gaussianBox1D(py, straightHalfH, invSqrt2Sigma);
        }
        acc += integrateRoundedCap(px, py, hx, hy, r, -hy, -straightHalfH, invSqrt2Sigma, cutoff);
        acc += integrateRoundedCap(px, py, hx, hy, r, straightHalfH, hy, invSqrt2Sigma, cutoff);
        return clamp(acc, 0.0f, 1.0f);
    }

    kernel void renderBackdropBGRA(
        device const uchar4* src [[buffer(0)]],
        device uchar4* dst [[buffer(1)]],
        constant BackdropUniforms& u [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.finalW || gid.y >= u.finalH) {
            return;
        }

        float px = float(gid.x) + 0.5f;
        float py = float(gid.y) + 0.5f;

        // Card center, half-extents & rounded-rectangle SDF in top-left pixel coordinates
        float padF = float(u.paddingPx);
        float hx = float(u.srcW) * 0.5f;
        float hy = float(u.srcH) * 0.5f;
        float cardCX = padF + hx;
        float cardCY = padF + hy;

        float2 rel = float2(fabs(px - cardCX), fabs(py - cardCY));
        float2 q = rel - float2(hx - u.cornerPx, hy - u.cornerPx);
        float sdf = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - u.cornerPx;
        float cardAlpha = clamp(0.5f - sdf, 0.0f, 1.0f);

        bool insideCardBounds =
            gid.x >= u.paddingPx && gid.x < u.paddingPx + u.srcW &&
            gid.y >= u.paddingPx && gid.y < u.paddingPx + u.srcH;
        ulong outIdx = ulong(gid.y) * ulong(u.finalW) + ulong(gid.x);

        // Fast path (~85-90% of pixels): strictly interior opaque card pixels outside the glass rim
        // are completely unaffected by the background gradient, drop shadow, and highlight rim.
        uchar4 sampledBGRA = uchar4(0);
        bool hasSampled = false;
        if (cardAlpha > 0.0f && insideCardBounds) {
            ulong sx = ulong(gid.x - u.paddingPx);
            ulong sy = ulong(gid.y - u.paddingPx);
            ulong srcIdx = sy * ulong(u.srcStridePixels) + sx;
            sampledBGRA = src[srcIdx];
            hasSampled = true;

            if (cardAlpha >= 1.0f &&
                (u.srcOpaque != 0u || sampledBGRA.w == uchar(255)) &&
                (u.drawRim == 0u || sdf <= -(u.rimWidth * 0.5f + 0.5f))) {
                dst[outIdx] = uchar4(sampledBGRA.x, sampledBGRA.y, sampledBGRA.z, uchar(255));
                return;
            }
        }

        // 1. Linear gradient matching CSS / CoreGraphics angleDegrees convention
        float cx = float(u.finalW) * 0.5f;
        float cy = float(u.finalH) * 0.5f;
        float proj = (px - cx) * u.gradDirX + (py - cy) * u.gradDirY;
        float t = clamp(0.5f + proj * u.invTwoHalfDiag, 0.0f, 1.0f);
        float3 startRGB = float3(u.startR, u.startG, u.startB);
        float3 endRGB = float3(u.endR, u.endG, u.endB);
        float3 rgb = mix(startRGB, endRGB, t);

        // 2. Analytical Gaussian rounded-rectangle drop shadow
        if (u.shadowSigma > 0.05f && u.shadowAlpha > 0.005f) {
            float spx = px - cardCX;
            float spy = py - (cardCY + u.shadowOffsetY);
            float cov = roundedBoxShadow(spx, spy, hx, hy, u.cornerPx, u.shadowSigma);
            float sa = clamp(cov * u.shadowAlpha, 0.0f, 1.0f);
            rgb *= (1.0f - sa);
        }

        // 3. Anti-aliased SDF rounded corner clip + premultiplied BGRA source-over composite
        if (hasSampled) {
            float3 srcRGB = float3(float(sampledBGRA.z), float(sampledBGRA.y), float(sampledBGRA.x)) * (1.0f / 255.0f);
            float srcA = (u.srcOpaque != 0u) ? 1.0f : (float(sampledBGRA.w) * (1.0f / 255.0f));

            float3 maskedRGB = srcRGB * cardAlpha;
            float maskedA = srcA * cardAlpha;
            rgb = maskedRGB + rgb * (1.0f - maskedA);
        }

        // 4. Subtle 1pt-scaled glass highlight rim (white @ 0.2 when cornerPx > 0.5)
        if (u.drawRim != 0u) {
            float halfRim = u.rimWidth * 0.5f;
            float rimDist = fabs(sdf) - halfRim;
            float rimCov = clamp(0.5f - rimDist, 0.0f, 1.0f);
            if (rimCov > 0.0f) {
                rgb = mix(rgb, float3(1.0f), 0.2f * rimCov);
            }
        }

        uchar outR = uchar(clamp(rint(rgb.x * 255.0f), 0.0f, 255.0f));
        uchar outG = uchar(clamp(rint(rgb.y * 255.0f), 0.0f, 255.0f));
        uchar outB = uchar(clamp(rint(rgb.z * 255.0f), 0.0f, 255.0f));
        dst[outIdx] = uchar4(outB, outG, outR, uchar(255));
    }
    """
}
