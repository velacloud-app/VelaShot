import Foundation

/// Pixel storage format for pure-Foundation image buffers in VelaShotCore.
public enum PixelFormat: String, Codable, Equatable, Hashable, Sendable {
    /// 4 bytes per pixel: R, G, B, A (unpremultiplied or premultiplied 8-bit sRGB).
    case rgba8
    /// 4 bytes per pixel: B, G, R, A (native macOS CoreVideo / ScreenCaptureKit 8-bit sRGB).
    case bgra8
    /// 1 byte per pixel: 8-bit luminance (0...255).
    case luma8

    public var bytesPerPixel: Int {
        switch self {
        case .rgba8, .bgra8: return 4
        case .luma8: return 1
        }
    }
}

/// Pure-Foundation pixel buffer abstraction keeping VelaShotCore free of AppKit/CoreGraphics.
public struct PixelBuffer: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int
    public let format: PixelFormat
    public var bytes: [UInt8]

    public var byteCount: Int { bytes.count }
    public var isEmpty: Bool { width <= 0 || height <= 0 || bytes.isEmpty }

    public init(width: Int, height: Int, format: PixelFormat = .rgba8, bytesPerRow: Int? = nil, bytes: [UInt8]) {
        let safeWidth = max(0, width)
        let safeHeight = max(0, height)
        let minStride = safeWidth * format.bytesPerPixel
        let stride = max(minStride, bytesPerRow ?? minStride)
        let required = stride * safeHeight
        self.width = safeWidth
        self.height = safeHeight
        self.format = format
        self.bytesPerRow = stride
        if bytes.count >= required {
            self.bytes = bytes
        } else {
            var padded = bytes
            padded.append(contentsOf: repeatElement(0, count: required - bytes.count))
            self.bytes = padded
        }
    }

    /// Creates a solid-filled RGBA8 buffer (primarily useful for composition and unit tests).
    public static func solidRGBA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> PixelBuffer {
        let w = max(0, width)
        let h = max(0, height)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        var i = 0
        while i < data.count {
            data[i] = r
            data[i + 1] = g
            data[i + 2] = b
            data[i + 3] = a
            i += 4
        }
        return PixelBuffer(width: w, height: h, format: .rgba8, bytes: data)
    }

    /// Creates a solid-filled BGRA8 buffer (native macOS CoreVideo byte order).
    public static func solidBGRA(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> PixelBuffer {
        let w = max(0, width)
        let h = max(0, height)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        var i = 0
        while i < data.count {
            data[i] = b
            data[i + 1] = g
            data[i + 2] = r
            data[i + 3] = a
            i += 4
        }
        return PixelBuffer(width: w, height: h, format: .bgra8, bytes: data)
    }

    @inline(__always)
    public func rgba(atX x: Int, y: Int) -> RGBA8Color {
        guard x >= 0, x < width, y >= 0, y < height else {
            return RGBA8Color(r: 0, g: 0, b: 0, a: 0)
        }
        switch format {
        case .rgba8:
            let offset = y * bytesPerRow + x * 4
            return RGBA8Color(r: bytes[offset], g: bytes[offset + 1], b: bytes[offset + 2], a: bytes[offset + 3])
        case .bgra8:
            let offset = y * bytesPerRow + x * 4
            return RGBA8Color(r: bytes[offset + 2], g: bytes[offset + 1], b: bytes[offset], a: bytes[offset + 3])
        case .luma8:
            let l = bytes[y * bytesPerRow + x]
            return RGBA8Color(r: l, g: l, b: l, a: 255)
        }
    }

    @inline(__always)
    public func luma(atX x: Int, y: Int) -> UInt8 {
        guard x >= 0, x < width, y >= 0, y < height else { return 0 }
        switch format {
        case .luma8:
            return bytes[y * bytesPerRow + x]
        case .rgba8:
            let offset = y * bytesPerRow + x * 4
            let r = Int(bytes[offset])
            let g = Int(bytes[offset + 1])
            let b = Int(bytes[offset + 2])
            return UInt8((77 * r + 150 * g + 29 * b) >> 8)
        case .bgra8:
            let offset = y * bytesPerRow + x * 4
            let b = Int(bytes[offset])
            let g = Int(bytes[offset + 1])
            let r = Int(bytes[offset + 2])
            return UInt8((77 * r + 150 * g + 29 * b) >> 8)
        }
    }

    /// Converts RGBA8/BGRA8 buffer to tight Luma8 buffer (returns self if already luma8 with tight stride).
    public func toLuma8() -> PixelBuffer {
        if format == .luma8 && bytesPerRow == width && bytes.count >= width * height {
            return self
        }
        guard width > 0, height > 0 else {
            return PixelBuffer(width: 0, height: 0, format: .luma8, bytesPerRow: 0, bytes: [])
        }
        let totalPixels = width * height
        let bpp = format.bytesPerPixel
        let requiredSrcBytes = (height - 1) * bytesPerRow + width * bpp
        let srcFormat = format
        let srcWidth = width
        let srcHeight = height
        let srcStride = bytesPerRow
        let out = [UInt8](unsafeUninitializedCapacity: totalPixels) { (dstBuf: inout UnsafeMutableBufferPointer<UInt8>, initializedCount: inout Int) in
            guard let dstBase = dstBuf.baseAddress else {
                initializedCount = 0
                return
            }
            let written: Int = bytes.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress,
                      srcBuf.count >= requiredSrcBytes else {
                    return 0
                }
                Self.writeLuma8(
                    srcBase: srcBase,
                    dstBase: dstBase,
                    format: srcFormat,
                    width: srcWidth,
                    height: srcHeight,
                    bytesPerRow: srcStride
                )
                return totalPixels
            }
            initializedCount = written
        }
        return PixelBuffer(width: width, height: height, format: .luma8, bytesPerRow: width, bytes: out)
    }

    private static func writeLuma8(
        srcBase: UnsafePointer<UInt8>,
        dstBase: UnsafeMutablePointer<UInt8>,
        format: PixelFormat,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) {
        switch format {
        case .luma8:
            if bytesPerRow == width {
                memcpy(dstBase, srcBase, width * height)
            } else {
                for y in 0..<height {
                    memcpy(
                        dstBase.advanced(by: y * width),
                        srcBase.advanced(by: y * bytesPerRow),
                        width
                    )
                }
            }
        case .rgba8:
            for y in 0..<height {
                let srcRow = srcBase.advanced(by: y * bytesPerRow)
                let dstRow = dstBase.advanced(by: y * width)
                var x = 0
                var srcOff = 0
                while x < width {
                    let r = Int(srcRow[srcOff])
                    let g = Int(srcRow[srcOff + 1])
                    let b = Int(srcRow[srcOff + 2])
                    let weighted: Int = 77 * r + 150 * g + 29 * b
                    dstRow[x] = UInt8(truncatingIfNeeded: weighted >> 8)
                    x += 1
                    srcOff += 4
                }
            }
        case .bgra8:
            for y in 0..<height {
                let srcRow = srcBase.advanced(by: y * bytesPerRow)
                let dstRow = dstBase.advanced(by: y * width)
                var x = 0
                var srcOff = 0
                while x < width {
                    let b = Int(srcRow[srcOff])
                    let g = Int(srcRow[srcOff + 1])
                    let r = Int(srcRow[srcOff + 2])
                    let weighted: Int = 77 * r + 150 * g + 29 * b
                    dstRow[x] = UInt8(truncatingIfNeeded: weighted >> 8)
                    x += 1
                    srcOff += 4
                }
            }
        }
    }

    /// Extracts a cropped tight-stride slice using exact intersection with valid buffer bounds.
    public func cropped(x: Int, y: Int, width cropW: Int, height cropH: Int) -> PixelBuffer {
        guard cropW > 0, cropH > 0, width > 0, height > 0, !bytes.isEmpty else {
            return PixelBuffer(width: 0, height: 0, format: format, bytesPerRow: 0, bytes: [])
        }
        let x1 = max(0, min(x, width))
        let y1 = max(0, min(y, height))
        let xEnd = x.addingReportingOverflow(cropW)
        let rawX2 = xEnd.overflow ? width : xEnd.partialValue
        let yEnd = y.addingReportingOverflow(cropH)
        let rawY2 = yEnd.overflow ? height : yEnd.partialValue
        let x2 = max(x1, min(rawX2, width))
        let y2 = max(y1, min(rawY2, height))
        let finalW = x2 - x1
        let finalH = y2 - y1
        guard finalW > 0, finalH > 0 else {
            return PixelBuffer(width: 0, height: 0, format: format, bytesPerRow: 0, bytes: [])
        }
        let bpp = format.bytesPerPixel
        let dstStride = finalW * bpp
        let totalBytes = dstStride * finalH
        let requiredSrcBytes = (y1 + finalH - 1) * bytesPerRow + x1 * bpp + dstStride
        let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { (dstBuf: inout UnsafeMutableBufferPointer<UInt8>, initializedCount: inout Int) in
            guard let dstBase = dstBuf.baseAddress else {
                initializedCount = 0
                return
            }
            let written: Int = bytes.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress,
                      srcBuf.count >= requiredSrcBytes else {
                    return 0
                }
                if x1 == 0 && finalW == width && bytesPerRow == dstStride {
                    memcpy(dstBase, srcBase.advanced(by: y1 * bytesPerRow), totalBytes)
                } else {
                    for row in 0..<finalH {
                        let srcPtr = srcBase.advanced(by: (y1 + row) * bytesPerRow + x1 * bpp)
                        let dstPtr = dstBase.advanced(by: row * dstStride)
                        memcpy(dstPtr, srcPtr, dstStride)
                    }
                }
                return totalBytes
            }
            initializedCount = written
        }
        return PixelBuffer(width: finalW, height: finalH, format: format, bytesPerRow: dstStride, bytes: out)
    }

    /// Fast box-sampled downscale preserving aspect ratio for lightweight live thumbnails.
    public func downsampled(maxWidth: Int) -> PixelBuffer {
        guard width > 0, height > 0, maxWidth > 0 else {
            return PixelBuffer(width: 0, height: 0, format: format, bytesPerRow: 0, bytes: [])
        }
        if width <= maxWidth {
            return cropped(x: 0, y: 0, width: width, height: height)
        }
        let targetW = maxWidth
        let targetH = max(1, Int((Double(height) * Double(targetW) / Double(width)).rounded()))
        let bpp = format.bytesPerPixel
        let dstStride = targetW * bpp
        let totalBytes = dstStride * targetH
        let scaleX = Double(width) / Double(targetW)
        let scaleY = Double(height) / Double(targetH)
        let requiredSrcBytes = (height - 1) * bytesPerRow + width * bpp
        let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { (dstBuf: inout UnsafeMutableBufferPointer<UInt8>, initializedCount: inout Int) in
            guard let dstBase = dstBuf.baseAddress else {
                initializedCount = 0
                return
            }
            let written: Int = bytes.withUnsafeBufferPointer { srcBuf in
                guard let srcBase = srcBuf.baseAddress,
                      srcBuf.count >= requiredSrcBytes else {
                    return 0
                }
                for dy in 0..<targetH {
                    let sy = min(height - 1, Int((Double(dy) + 0.5) * scaleY))
                    let srcRow = srcBase.advanced(by: sy * bytesPerRow)
                    let dstRow = dstBase.advanced(by: dy * dstStride)
                    for dx in 0..<targetW {
                        let sx = min(width - 1, Int((Double(dx) + 0.5) * scaleX))
                        let sOff = sx * bpp
                        let dOff = dx * bpp
                        for c in 0..<bpp {
                            dstRow[dOff + c] = srcRow[sOff + c]
                        }
                    }
                }
                return totalBytes
            }
            initializedCount = written
        }
        return PixelBuffer(width: targetW, height: targetH, format: format, bytesPerRow: dstStride, bytes: out)
    }
}
