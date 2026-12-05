import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VelaShotCore

/// Errors thrown when encoding or writing exported screenshots.
public enum ExportError: Error, LocalizedError, Sendable {
    case encodingFailed(ImageExportFormat)
    case destinationDirectoryInvalid(String)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed(let format):
            let fmt = format.rawValue.uppercased()
            return L10n.pick(
                zh: "无法将图像编码为 \(fmt) 格式。",
                en: "Failed to encode image as \(fmt)."
            )
        case .destinationDirectoryInvalid(let path):
            return L10n.pick(
                zh: "导出目录无效：\(path)",
                en: "Invalid export directory: \(path)"
            )
        }
    }
}

/// Clipboard, ImageIO encoding, interactive Save panel, and atomic Auto-Archive export service.
public enum ExportService {
    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Maximum total pixel count eligible for lazy on-demand LZW-compressed TIFF clipboard serialization (~32 MP).
    private static let maxLazyTIFFPixels = 32_000_000

    /// Dedicated background serial queue for non-blocking auto-archive encoding and atomic disk writes.
    private static let archiveQueue = DispatchQueue(
        label: "app.velacloud.velashot.archive",
        qos: .utility
    )

    @MainActor
    private static var copyGuardGeneration: UInt64 = 0
    @MainActor
    private static var copyGuardTask: Task<Void, Never>?

    /// Lazily encodes lossless LZW TIFF only if a legacy paste target actually requests `.tiff`,
    /// avoiding 50–300 ms of synchronous TIFF encoding on every copy while modern apps read `.png`.
    private final class LazyTIFFPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
        private var image: CGImage?
        private let scale: Double
        private var cachedTIFFData: Data?

        init(image: CGImage, scale: Double) {
            self.image = image
            self.scale = scale
            super.init()
        }

        func pasteboard(
            _ pasteboard: NSPasteboard?,
            item: NSPasteboardItem,
            provideDataForType type: NSPasteboard.PasteboardType
        ) {
            guard type == .tiff else { return }
            if let cached = cachedTIFFData {
                item.setData(cached, forType: .tiff)
                return
            }
            guard let img = image else { return }
            let encoded = ExportService.encode(
                image: img,
                format: .tiff,
                jpegQuality: 1.0,
                scale: scale,
                compressTIFF: true
            )
                ?? NSBitmapImageRep(cgImage: img).tiffRepresentation(using: .lzw, factor: 1.0)
                ?? NSBitmapImageRep(cgImage: img).tiffRepresentation
            if let encoded, !encoded.isEmpty {
                cachedTIFFData = encoded
                item.setData(encoded, forType: .tiff)
            }
        }

        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
            // Immediately release retained pixel buffer once ownership transfers away.
            image = nil
            cachedTIFFData = nil
        }
    }

    /// Writes lossless `.png` eagerly (plus lazy on-demand LZW-compressed `.tiff` via
    /// `NSPasteboardItemDataProvider` for legacy AppKit compatibility) to `pasteboard`
    /// (defaults to `NSPasteboard.general`) on `@MainActor`, embeds accurate Retina DPI,
    /// verifies the committed pasteboard write without copying image bytes back across XPC,
    /// falls back across legacy `declareTypes`/`NSImage` paths before reporting success, and
    /// arms a brief post-copy guard on `.general` against in-flight external drag-selection
    /// probes restoring a stale pre-drag snapshot.
    @MainActor
    public static func copyToClipboard(
        image: CGImage,
        scale: Double = 1.0,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }

        let isGeneral = (pasteboard === NSPasteboard.general)
        if isGeneral {
            cancelPendingCopyGuard()
        }

        let safeScale = scale > 0 ? scale : 1.0
        let pngData = encode(image: image, format: .png, jpegQuality: 1.0, scale: safeScale)
        let pixelProduct = image.width.multipliedReportingOverflow(by: image.height)
        let allowLazyTIFF = !pixelProduct.overflow && pixelProduct.partialValue <= maxLazyTIFFPixels

        // Only encode TIFF eagerly if PNG encoding unexpectedly failed.
        let eagerTIFFData: Data?
        if pngData == nil && allowLazyTIFF {
            eagerTIFFData = encode(image: image, format: .tiff, jpegQuality: 1.0, scale: safeScale, compressTIFF: true)
                ?? NSBitmapImageRep(cgImage: image).tiffRepresentation(using: .lzw, factor: 1.0)
                ?? NSBitmapImageRep(cgImage: image).tiffRepresentation
        } else {
            eagerTIFFData = nil
        }

        guard pngData != nil || eagerTIFFData != nil else { return false }

        guard let writtenChangeCount = writeVerifiedImageData(
            pngData: pngData,
            eagerTIFFData: eagerTIFFData,
            lazyTIFFSource: (pngData != nil && allowLazyTIFF) ? (image: image, scale: safeScale) : nil,
            fallbackImage: image,
            scale: safeScale,
            to: pasteboard
        ) else {
            return false
        }

        if isGeneral {
            scheduleTransientProbeGuard(
                writtenChangeCount: writtenChangeCount,
                pngData: pngData,
                eagerTIFFData: eagerTIFFData,
                lazyTIFFSource: (pngData != nil && allowLazyTIFF) ? (image: image, scale: safeScale) : nil,
                on: pasteboard
            )
        }
        return true
    }

    /// Writes plain UTF-8 text to `pasteboard` (defaults to `NSPasteboard.general`) on `@MainActor`
    /// and verifies the write without ever logging clipboard text.
    @MainActor
    public static func copyTextToClipboard(
        _ text: String,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        if pasteboard === NSPasteboard.general {
            cancelPendingCopyGuard()
        }
        let changeCount = pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return false }
        return pasteboard.changeCount == changeCount
            && pasteboard.availableType(from: [.string]) != nil
    }

    @MainActor
    private static func writeVerifiedImageData(
        pngData: Data?,
        eagerTIFFData: Data?,
        lazyTIFFSource: (image: CGImage, scale: Double)?,
        fallbackImage: CGImage?,
        scale: Double,
        to pasteboard: NSPasteboard
    ) -> Int? {
        // Primary path: single multi-representation NSPasteboardItem (eager .png, lazy on-demand .tiff).
        let primaryChangeCount = pasteboard.clearContents()
        let item = NSPasteboardItem()
        if let pngData {
            item.setData(pngData, forType: .png)
        }
        if let eagerTIFFData {
            item.setData(eagerTIFFData, forType: .tiff)
        } else if let lazyTIFFSource {
            let provider = LazyTIFFPasteboardProvider(image: lazyTIFFSource.image, scale: lazyTIFFSource.scale)
            item.setDataProvider(provider, forTypes: [.tiff])
        }
        if pasteboard.writeObjects([item]),
           verifyImageWrite(on: pasteboard, expectedChangeCount: primaryChangeCount) {
            return primaryChangeCount
        }

        // Fallback 1: explicit declareTypes + setData for legacy pasteboard interop.
        var types: [NSPasteboard.PasteboardType] = []
        if pngData != nil { types.append(.png) }
        if eagerTIFFData != nil { types.append(.tiff) }
        if !types.isEmpty {
            let declaredChangeCount = pasteboard.declareTypes(types, owner: nil)
            var anySet = false
            if let pngData {
                anySet = pasteboard.setData(pngData, forType: .png) || anySet
            }
            if let eagerTIFFData {
                anySet = pasteboard.setData(eagerTIFFData, forType: .tiff) || anySet
            }
            if anySet, verifyImageWrite(on: pasteboard, expectedChangeCount: declaredChangeCount) {
                return declaredChangeCount
            }
        }

        // Fallback 2: direct NSImage pasteboard writing.
        guard let fallbackImage else { return nil }
        let fallbackChangeCount = pasteboard.clearContents()
        let logicalSize = NSSize(
            width: max(1.0, Double(fallbackImage.width) / scale),
            height: max(1.0, Double(fallbackImage.height) / scale)
        )
        let nsImage = NSImage(cgImage: fallbackImage, size: logicalSize)
        if pasteboard.writeObjects([nsImage]),
           verifyImageWrite(on: pasteboard, expectedChangeCount: fallbackChangeCount) {
            return fallbackChangeCount
        }
        return nil
    }

    @MainActor
    private static func cancelPendingCopyGuard() {
        copyGuardGeneration &+= 1
        copyGuardTask?.cancel()
        copyGuardTask = nil
    }

    @MainActor
    private static func scheduleTransientProbeGuard(
        writtenChangeCount: Int,
        pngData: Data?,
        eagerTIFFData: Data?,
        lazyTIFFSource: (image: CGImage, scale: Double)?,
        on pasteboard: NSPasteboard
    ) {
        copyGuardGeneration &+= 1
        let expectedGeneration = copyGuardGeneration
        copyGuardTask?.cancel()

        // Guard window covers in-flight external drag-selection probes (e.g. VelaTap's 150ms poll + 20ms
        // deferred restore, or PopClip/Bob/Easydict's ~200–300ms restore) if the user confirms a copy
        // immediately after releasing a mouse drag.
        let checkDelaysNs: [UInt64] = [
            40_000_000,   // +40ms
            60_000_000,   // +100ms
            100_000_000,  // +200ms
            150_000_000   // +350ms
        ]

        copyGuardTask = Task { @MainActor in
            defer {
                if copyGuardGeneration == expectedGeneration {
                    copyGuardTask = nil
                }
            }
            for delayNs in checkDelaysNs {
                try? await Task.sleep(nanoseconds: delayNs)
                if Task.isCancelled || copyGuardGeneration != expectedGeneration {
                    return
                }
                let currentCount = pasteboard.changeCount
                if currentCount == writtenChangeCount {
                    continue
                }

                var typeIDs = collectPasteboardTypeIdentifiers(from: pasteboard)
                var confirmedEmptyAfterSettle = false
                if typeIDs.isEmpty {
                    // Wait briefly so a normal app mid-way between clearContents() and setData() settles.
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    if Task.isCancelled || copyGuardGeneration != expectedGeneration {
                        return
                    }
                    if pasteboard.changeCount == currentCount {
                        typeIDs = collectPasteboardTypeIdentifiers(from: pasteboard)
                        confirmedEmptyAfterSettle = typeIDs.isEmpty
                    } else {
                        return
                    }
                }

                if OverlayInteractionPolicy.shouldReassertImageClipboardAfterTransientOverwrite(
                    writtenChangeCount: writtenChangeCount,
                    currentChangeCount: currentCount,
                    availableTypeIdentifiers: typeIDs,
                    confirmedEmptyAfterSettle: confirmedEmptyAfterSettle
                ) {
                    _ = writeVerifiedImageData(
                        pngData: pngData,
                        eagerTIFFData: eagerTIFFData,
                        lazyTIFFSource: lazyTIFFSource,
                        fallbackImage: nil,
                        scale: 1.0,
                        to: pasteboard
                    )
                }
                // Stop after observing the first external mutation (at most one re-assertion; never loop).
                return
            }
        }
    }

    @MainActor
    private static func collectPasteboardTypeIdentifiers(from pasteboard: NSPasteboard) -> Set<String> {
        var result: Set<String> = []
        if let topTypes = pasteboard.types {
            for type in topTypes {
                result.insert(type.rawValue)
            }
        }
        if let firstItemTypes = pasteboard.pasteboardItems?.first?.types {
            for type in firstItemTypes {
                result.insert(type.rawValue)
            }
        }
        return result
    }

    /// Zero-copy pasteboard commitment check (avoids pulling multi-MB image buffers back across XPC).
    @MainActor
    private static func verifyImageWrite(on pasteboard: NSPasteboard, expectedChangeCount: Int) -> Bool {
        guard pasteboard.changeCount == expectedChangeCount else { return false }
        return pasteboard.availableType(from: [.png, .tiff]) != nil
    }

    /// Encodes `image` into `.png`, `.jpeg`, or `.tiff` bytes via `ImageIO` (`CGImageDestination`).
    public static func encode(
        image: CGImage,
        format: ImageExportFormat,
        jpegQuality: Double,
        scale: Double = 1.0,
        compressTIFF: Bool = false
    ) -> Data? {
        guard image.width > 0, image.height > 0 else { return nil }

        let targetImage: CGImage
        if format == .jpeg && hasAlphaChannel(image) {
            targetImage = flattenedOpaqueImage(image) ?? image
        } else {
            targetImage = image
        }

        let mutableData = NSMutableData()
        let typeIdentifier = utType(for: format).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(mutableData, typeIdentifier, 1, nil) else {
            return nil
        }

        let safeScale = scale > 0 ? scale : 1.0
        let dpi = 72.0 * max(1.0, safeScale)
        var options: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        if format == .jpeg {
            let clampedQuality = min(1.0, max(0.3, jpegQuality))
            options[kCGImageDestinationLossyCompressionQuality] = clampedQuality
        } else if format == .tiff && compressTIFF {
            // TIFF Compression 5 = lossless LZW (10x–100x smaller than uncompressed TIFF for clipboard IPC).
            options[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFCompression: 5
            ]
        }

        CGImageDestinationAddImage(destination, targetImage, options as CFDictionary)
        if CGImageDestinationFinalize(destination) {
            return mutableData as Data
        }

        // Fallback: normalize wide-gamut/HDR or exotic backing pixel formats into 8-bit sRGB and retry once.
        guard let normalized = normalizedSRGBImage(targetImage, opaque: format == .jpeg) else {
            return nil
        }
        let retryData = NSMutableData()
        guard let retryDest = CGImageDestinationCreateWithData(retryData, typeIdentifier, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(retryDest, normalized, options as CFDictionary)
        guard CGImageDestinationFinalize(retryDest) else {
            return nil
        }
        return retryData as Data
    }

    /// Encodes and atomically saves `image` to `url`, creating intermediate directories as needed.
    public static func saveImage(
        _ image: CGImage,
        to url: URL,
        format: ImageExportFormat,
        jpegQuality: Double
    ) throws {
        guard let data = encode(image: image, format: format, jpegQuality: jpegQuality) else {
            throw ExportError.encodingFailed(format)
        }
        let parentDir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Presents an interactive `NSSavePanel` and writes `image` to the chosen destination.
    /// Returns the saved file `URL`, or `nil` if the user cancelled or saving failed.
    @MainActor
    public static func saveWithPanel(
        image: CGImage,
        suggestedFileName: String,
        format: ImageExportFormat,
        jpegQuality: Double,
        parentWindow: NSWindow? = nil
    ) -> URL? {
        NSApp.activate()

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = suggestedFileName

        let primaryType = utType(for: format)
        var allowedTypes: [UTType] = [primaryType]
        for candidate in [UTType.png, UTType.jpeg, UTType.tiff] where !allowedTypes.contains(candidate) {
            allowedTypes.append(candidate)
        }
        panel.allowedContentTypes = allowedTypes
        panel.allowsOtherFileTypes = false

        if let parentWindow {
            panel.level = NSWindow.Level(rawValue: max(panel.level.rawValue, parentWindow.level.rawValue + 1))
        }

        let response = panel.runModal()
        guard response == .OK, let destinationURL = panel.url else {
            return nil
        }

        let resolvedFormat = inferFormat(from: destinationURL, fallback: format)
        do {
            try saveImage(image, to: destinationURL, format: resolvedFormat, jpegQuality: jpegQuality)
            return destinationURL
        } catch {
            return nil
        }
    }

    /// Dispatches `autoArchiveIfEnabled(image:config:appName:)` asynchronously onto a dedicated
    /// `.utility` serial queue so disk encoding and atomic file I/O never stall `@MainActor`,
    /// toast feedback, or app reactivation after clipboard copy.
    public static func autoArchiveInBackgroundIfEnabled(
        image: CGImage,
        config: ShotConfig,
        appName: String?
    ) {
        guard config.autoArchiveEnabled, image.width > 0, image.height > 0 else {
            return
        }
        archiveQueue.async {
            _ = autoArchiveIfEnabled(image: image, config: config, appName: appName)
        }
    }

    /// Atomically archives `image` to `config.autoArchiveDirectory` when `config.autoArchiveEnabled == true`.
    /// Safely expands `~`, creates directories if needed, resolves `FileNameTemplate`, and avoids overwriting collisions.
    public static func autoArchiveIfEnabled(
        image: CGImage,
        config: ShotConfig,
        appName: String?
    ) -> URL? {
        guard config.autoArchiveEnabled, image.width > 0, image.height > 0 else {
            return nil
        }

        let rawDir = config.autoArchiveDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let dirToExpand = rawDir.isEmpty ? "~/Pictures/VelaShot" : rawDir
        let expandedPath = (dirToExpand as NSString).expandingTildeInPath
        guard !expandedPath.isEmpty else { return nil }

        let directoryURL = URL(fileURLWithPath: expandedPath, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let fileName = FileNameTemplate.resolve(
            template: config.fileNameTemplate,
            date: Date(),
            width: image.width,
            height: image.height,
            appName: appName,
            format: config.exportFormat
        )
        let targetURL = uniqueDestinationURL(in: directoryURL, fileName: fileName)

        do {
            try saveImage(image, to: targetURL, format: config.exportFormat, jpegQuality: config.jpegQuality)
            return targetURL
        } catch {
            return nil
        }
    }

    // MARK: - Private Helpers

    private static func utType(for format: ImageExportFormat) -> UTType {
        switch format {
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        }
    }

    private static func inferFormat(from url: URL, fallback: ImageExportFormat) -> ImageExportFormat {
        switch url.pathExtension.lowercased() {
        case "png":
            return .png
        case "jpg", "jpeg":
            return .jpeg
        case "tif", "tiff":
            return .tiff
        default:
            return fallback
        }
    }

    private static func hasAlphaChannel(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    private static func normalizedSRGBImage(_ image: CGImage, opaque: Bool) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let alphaInfo: CGImageAlphaInfo = opaque ? .noneSkipFirst : .premultipliedFirst
        let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        if opaque {
            ctx.setFillColor(CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func flattenedOpaqueImage(_ image: CGImage) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(CGColor(colorSpace: sRGBColorSpace, components: [1, 1, 1, 1]) ?? CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private static func uniqueDestinationURL(in directoryURL: URL, fileName: String) -> URL {
        let fm = FileManager.default
        let initialURL = directoryURL.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: initialURL.path) {
            return initialURL
        }
        let ext = initialURL.pathExtension
        let base = initialURL.deletingPathExtension().lastPathComponent
        for suffix in 1...9999 {
            let candidateName = ext.isEmpty ? "\(base)_\(suffix)" : "\(base)_\(suffix).\(ext)"
            let candidateURL = directoryURL.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
        }
        let fallbackName = ext.isEmpty
            ? "\(base)_\(UUID().uuidString.prefix(8))"
            : "\(base)_\(UUID().uuidString.prefix(8)).\(ext)"
        return directoryURL.appendingPathComponent(fallbackName)
    }
}
