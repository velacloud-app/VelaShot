import Accelerate
import AppKit
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import VelaShotCore

/// Bridges CoreGraphics / CoreVideo image surfaces with VelaShotCore's pure-Foundation `PixelBuffer`.
public enum PixelBufferBridge {
    private static let sharedCIContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])

    /// Renders a `CGImage` into a tight-stride sRGB RGBA8 (`premultipliedLast`) `PixelBuffer`.
    public static func makePixelBuffer(from cgImage: CGImage) -> PixelBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !totalOverflow, totalBytes > 0 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        var rendered = false
        let bytes = [UInt8](unsafeUninitializedCapacity: totalBytes) { buffer, initializedCount in
            guard let baseAddress = buffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                initializedCount = 0
                return
            }

            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            initializedCount = totalBytes
            rendered = true
        }

        guard rendered else { return nil }
        return PixelBuffer(
            width: width,
            height: height,
            format: .rgba8,
            bytesPerRow: bytesPerRow,
            bytes: bytes
        )
    }

    /// Converts a `CVPixelBuffer` (fast-path SIMD BGRA32 -> RGBA8 with optional pixel crop) into a tight `PixelBuffer`.
    public static func makePixelBuffer(
        from cvPixelBuffer: CVPixelBuffer,
        cropPixelRect: CGRect? = nil
    ) -> PixelBuffer? {
        let srcWidth = CVPixelBufferGetWidth(cvPixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(cvPixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let cropX: Int
        let cropY: Int
        let cropW: Int
        let cropH: Int

        if let crop = cropPixelRect {
            let std = crop.standardized
            let clampedX = max(0, min(srcWidth, Int(std.origin.x.rounded())))
            let clampedY = max(0, min(srcHeight, Int(std.origin.y.rounded())))
            let clampedW = max(0, min(srcWidth - clampedX, Int(std.width.rounded())))
            let clampedH = max(0, min(srcHeight - clampedY, Int(std.height.rounded())))
            cropX = clampedX
            cropY = clampedY
            cropW = clampedW
            cropH = clampedH
        } else {
            cropX = 0
            cropY = 0
            cropW = srcWidth
            cropH = srcHeight
        }

        guard cropW > 0, cropH > 0 else { return nil }

        let pixelFormat = CVPixelBufferGetPixelFormatType(cvPixelBuffer)

        if pixelFormat == kCVPixelFormatType_32BGRA ||
            pixelFormat == kCVPixelFormatType_32RGBA ||
            pixelFormat == kCVPixelFormatType_32ARGB {
            let lockStatus = CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly)
            guard lockStatus == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(cvPixelBuffer) else {
                return nil
            }

            let srcBytesPerRow = CVPixelBufferGetBytesPerRow(cvPixelBuffer)
            guard srcBytesPerRow >= (cropX + cropW) * 4 else {
                return nil
            }

            let (dstBytesPerRow, rowOverflow) = cropW.multipliedReportingOverflow(by: 4)
            let (totalBytes, totalOverflow) = dstBytesPerRow.multipliedReportingOverflow(by: cropH)
            guard !rowOverflow, !totalOverflow, totalBytes > 0 else { return nil }

            let srcOffset = cropY * srcBytesPerRow + cropX * 4
            let srcStart = baseAddress.advanced(by: srcOffset)

            var converted = false
            let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { dstBuffer, initializedCount in
                guard let dstBytes = dstBuffer.baseAddress else {
                    initializedCount = 0
                    return
                }
                let dstBase = UnsafeMutableRawPointer(dstBytes)

                switch pixelFormat {
                case kCVPixelFormatType_32RGBA:
                    if srcBytesPerRow == dstBytesPerRow && cropX == 0 {
                        memcpy(dstBase, srcStart, totalBytes)
                    } else {
                        for row in 0..<cropH {
                            let sPtr = srcStart.advanced(by: row * srcBytesPerRow)
                            let dPtr = dstBase.advanced(by: row * dstBytesPerRow)
                            memcpy(dPtr, sPtr, dstBytesPerRow)
                        }
                    }
                    initializedCount = totalBytes
                    converted = true

                case kCVPixelFormatType_32BGRA:
                    var srcVImage = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcStart),
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: srcBytesPerRow
                    )
                    var dstVImage = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: dstBytesPerRow
                    )
                    // BGRA [0:B, 1:G, 2:R, 3:A] -> RGBA [2:R, 1:G, 0:B, 3:A]
                    let permuteMap: [UInt8] = [2, 1, 0, 3]
                    let err = vImagePermuteChannels_ARGB8888(
                        &srcVImage,
                        &dstVImage,
                        permuteMap,
                        vImage_Flags(kvImageNoFlags)
                    )
                    if err != kvImageNoError {
                        let srcBytes = srcStart.assumingMemoryBound(to: UInt8.self)
                        for row in 0..<cropH {
                            let sRow = row * srcBytesPerRow
                            let dRow = row * dstBytesPerRow
                            var x = 0
                            while x < dstBytesPerRow {
                                dstBytes[dRow + x] = srcBytes[sRow + x + 2]
                                dstBytes[dRow + x + 1] = srcBytes[sRow + x + 1]
                                dstBytes[dRow + x + 2] = srcBytes[sRow + x]
                                dstBytes[dRow + x + 3] = srcBytes[sRow + x + 3]
                                x += 4
                            }
                        }
                    }
                    initializedCount = totalBytes
                    converted = true

                case kCVPixelFormatType_32ARGB:
                    var srcVImage = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcStart),
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: srcBytesPerRow
                    )
                    var dstVImage = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: dstBytesPerRow
                    )
                    // ARGB [0:A, 1:R, 2:G, 3:B] -> RGBA [1:R, 2:G, 3:B, 0:A]
                    let permuteMap: [UInt8] = [1, 2, 3, 0]
                    let err = vImagePermuteChannels_ARGB8888(
                        &srcVImage,
                        &dstVImage,
                        permuteMap,
                        vImage_Flags(kvImageNoFlags)
                    )
                    if err != kvImageNoError {
                        let srcBytes = srcStart.assumingMemoryBound(to: UInt8.self)
                        for row in 0..<cropH {
                            let sRow = row * srcBytesPerRow
                            let dRow = row * dstBytesPerRow
                            var x = 0
                            while x < dstBytesPerRow {
                                dstBytes[dRow + x] = srcBytes[sRow + x + 1]
                                dstBytes[dRow + x + 1] = srcBytes[sRow + x + 2]
                                dstBytes[dRow + x + 2] = srcBytes[sRow + x + 3]
                                dstBytes[dRow + x + 3] = srcBytes[sRow + x]
                                x += 4
                            }
                        }
                    }
                    initializedCount = totalBytes
                    converted = true

                default:
                    initializedCount = 0
                }
            }

            guard converted else { return nil }
            return PixelBuffer(
                width: cropW,
                height: cropH,
                format: .rgba8,
                bytesPerRow: dstBytesPerRow,
                bytes: out
            )
        }

        // Fallback path for non-32-bit packed formats (e.g. YCbCr 420v/420f or 10-bit surfaces).
        let ciImage = CIImage(cvPixelBuffer: cvPixelBuffer)
        let ciCropRect = CGRect(
            x: cropX,
            y: srcHeight - cropY - cropH,
            width: cropW,
            height: cropH
        )
        guard let cgImage = sharedCIContext.createCGImage(ciImage, from: ciCropRect) else {
            return nil
        }
        return makePixelBuffer(from: cgImage)
    }

    /// Creates a `CGImage` backed by an owned copy of `buffer`'s pixel bytes (`.rgba8` or `.luma8`).
    public static func makeCGImage(from buffer: PixelBuffer) -> CGImage? {
        guard !buffer.isEmpty else { return nil }
        let requiredByteCount = buffer.bytesPerRow * buffer.height
        guard requiredByteCount > 0, buffer.bytes.count >= requiredByteCount else { return nil }

        let data = Data(buffer.bytes.prefix(requiredByteCount))
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }

        switch buffer.format {
        case .rgba8:
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            )
            return CGImage(
                width: buffer.width,
                height: buffer.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: buffer.bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )

        case .luma8:
            let colorSpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
            return CGImage(
                width: buffer.width,
                height: buffer.height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: buffer.bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }
    }

    /// Convenience helper creating an `NSImage` sized cleanly in logical points for UI previews.
    public static func makeNSImage(from buffer: PixelBuffer, scaleFactor: Double = 1.0) -> NSImage? {
        guard let cgImage = makeCGImage(from: buffer) else { return nil }
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        let logicalSize = NSSize(
            width: Double(buffer.width) / scale,
            height: Double(buffer.height) / scale
        )
        return NSImage(cgImage: cgImage, size: logicalSize)
    }
}
