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
    private struct ActiveClipboardPromise {
        weak var provider: PromiseImagePasteboardProvider?
        let expectedChangeCount: Int
    }

    @MainActor
    private static var copyGuardGeneration: UInt64 = 0
    @MainActor
    private static var copyGuardTask: Task<Void, Never>?
    @MainActor
    private static var activeClipboardPromise: ActiveClipboardPromise?

    /// Shared in-flight speculative fast PNG encoding box launched immediately on clipboard copy.
    /// Shared safely between `PromiseImagePasteboardProvider` and the short-lived 350 ms probe guard
    /// so re-assertion never re-encodes the image.
    private final class SpeculativePNGBox: @unchecked Sendable {
        private let lock = NSLock()
        private let group = DispatchGroup()
        private var cachedData: Data?
        private var isCompleted: Bool = false

        init(image: CGImage, scale: Double) {
            group.enter()
            // Capture `self` strongly for the short-lived (~10-40ms) encode task so
            // `group.enter()` and `group.leave()` remain strictly balanced.
            DispatchQueue.global(qos: .userInitiated).async {
                defer { self.group.leave() }
                let encoded = ExportService.encode(
                    image: image,
                    format: .png,
                    jpegQuality: 1.0,
                    scale: scale,
                    pngPreset: .fastClipboard
                )
                self.lock.lock()
                self.cachedData = encoded
                self.isCompleted = true
                self.lock.unlock()
            }
        }

        func completedDataIfReady() -> (isReady: Bool, data: Data?) {
            lock.lock()
            let result = (isCompleted, cachedData)
            lock.unlock()
            return result
        }

        func waitForPNGData() -> Data? {
            lock.lock()
            if isCompleted {
                let data = cachedData
                lock.unlock()
                return data
            }
            lock.unlock()

            group.wait()

            lock.lock()
            let data = cachedData
            lock.unlock()
            return data
        }
    }

    /// Non-blocking promise data provider for `NSPasteboard.general`: registers `.png` (plus optional
    /// `.tiff`) in `<0.2 ms` while fast 8-core Level 1 PNG encoding runs speculatively in the background.
    private final class PromiseImagePasteboardProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var image: CGImage?
        let scale: Double
        private let allowTIFF: Bool
        private var pngBox: SpeculativePNGBox?
        private var cachedTIFFData: Data?
        private var didMaterializePNG: Bool = false
        private var isFinished: Bool = false

        init(image: CGImage, scale: Double, allowTIFF: Bool, pngBox: SpeculativePNGBox) {
            self.image = image
            self.scale = scale
            self.allowTIFF = allowTIFF
            self.pngBox = pngBox
            super.init()
        }

        var hasMaterializedPNG: Bool {
            lock.lock()
            let value = didMaterializePNG
            lock.unlock()
            return value
        }

        func waitForPNGData() -> Data? {
            lock.lock()
            let box = isFinished ? nil : pngBox
            lock.unlock()
            return box?.waitForPNGData()
        }

        func pasteboard(
            _ pasteboard: NSPasteboard?,
            item: NSPasteboardItem,
            provideDataForType type: NSPasteboard.PasteboardType
        ) {
            if type == .png {
                lock.lock()
                let box = isFinished ? nil : pngBox
                lock.unlock()
                guard let box, let pngData = box.waitForPNGData(), !pngData.isEmpty else {
                    return
                }
                lock.lock()
                if !isFinished {
                    didMaterializePNG = true
                }
                lock.unlock()
                item.setData(pngData, forType: .png)
                return
            }

            if type == .tiff {
                guard allowTIFF else { return }
                lock.lock()
                if isFinished {
                    lock.unlock()
                    return
                }
                if let cached = cachedTIFFData {
                    lock.unlock()
                    item.setData(cached, forType: .tiff)
                    return
                }
                let sourceImage = image
                lock.unlock()

                guard let img = sourceImage else { return }
                let encoded = ExportService.encode(
                    image: img,
                    format: .tiff,
                    jpegQuality: 1.0,
                    scale: scale,
                    compressTIFF: true
                )
                    ?? NSBitmapImageRep(cgImage: img).tiffRepresentation(using: .lzw, factor: 1.0)
                    ?? NSBitmapImageRep(cgImage: img).tiffRepresentation

                guard let encoded, !encoded.isEmpty else { return }
                lock.lock()
                if !isFinished {
                    cachedTIFFData = encoded
                }
                lock.unlock()
                item.setData(encoded, forType: .tiff)
            }
        }

        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
            // Immediately release retained pixel buffers and cached bytes once ownership transfers away.
            lock.lock()
            isFinished = true
            image = nil
            pngBox = nil
            cachedTIFFData = nil
            lock.unlock()
        }
    }

    /// Lazily encodes lossless LZW TIFF only if a legacy paste target actually requests `.tiff`,
    /// used when `.png` is already materialized eagerly (isolated pasteboards or post-encode re-assert).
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

    /// Materializes any unfulfilled promised PNG screenshot onto `NSPasteboard.general` right before
    /// app termination so quitting VelaShot never loses the user's copied screenshot.
    /// Does nothing if the clipboard was replaced externally or `.png` was already materialized.
    @MainActor
    public static func flushPendingClipboardBeforeTermination() {
        cancelPendingCopyGuard()
        guard let active = activeClipboardPromise else { return }
        activeClipboardPromise = nil

        guard let provider = active.provider else { return }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == active.expectedChangeCount else { return }
        guard !provider.hasMaterializedPNG else { return }

        guard let pngData = provider.waitForPNGData(), !pngData.isEmpty else { return }
        _ = writeVerifiedImageData(
            pngData: pngData,
            eagerTIFFData: nil,
            lazyTIFFSource: nil,
            fallbackImage: nil,
            scale: provider.scale,
            to: pasteboard
        )
    }

    /// Writes `image` to `pasteboard` (defaults to `NSPasteboard.general`) on `@MainActor`.
    ///
    /// - For `NSPasteboard.general`: registers an instant `<0.2 ms` promise provider for `.png`
    ///   (plus lazy `.tiff` when within `maxLazyTIFFPixels`) and launches a speculative 8-core
    ///   Level 1 PNG encode in the background so `⌘V` delivers bytes in ~0.05 ms with zero UI stall.
    /// - For isolated non-general pasteboards (such as tests): materializes `.png` synchronously
    ///   using fast 8-core Level 1 PNG encoding so immediate pasteboard reads succeed deterministically.
    @MainActor
    public static func copyToClipboard(
        image: CGImage,
        scale: Double = 1.0,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard image.width > 0, image.height > 0 else { return false }

        let isGeneral = (pasteboard === NSPasteboard.general)
        let safeScale = scale > 0 ? scale : 1.0
        let pixelProduct = image.width.multipliedReportingOverflow(by: image.height)
        let allowLazyTIFF = !pixelProduct.overflow && pixelProduct.partialValue <= maxLazyTIFFPixels

        if isGeneral {
            cancelPendingCopyGuard()
            activeClipboardPromise = nil

            let pngBox = SpeculativePNGBox(image: image, scale: safeScale)
            let provider = PromiseImagePasteboardProvider(
                image: image,
                scale: safeScale,
                allowTIFF: allowLazyTIFF,
                pngBox: pngBox
            )
            let promisedTypes: [NSPasteboard.PasteboardType] = allowLazyTIFF ? [.png, .tiff] : [.png]

            let primaryChangeCount = pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: promisedTypes)
            if pasteboard.writeObjects([item]),
               verifyImageWrite(on: pasteboard, expectedChangeCount: primaryChangeCount) {
                activeClipboardPromise = ActiveClipboardPromise(
                    provider: provider,
                    expectedChangeCount: primaryChangeCount
                )
                scheduleTransientProbeGuard(
                    writtenChangeCount: primaryChangeCount,
                    image: image,
                    scale: safeScale,
                    allowLazyTIFF: allowLazyTIFF,
                    pngBox: pngBox,
                    on: pasteboard
                )
                return true
            }

            // Fallback if promise registration unexpectedly failed: wait for the in-flight PNG encode
            // and write via the full materialized fallback ladder.
            let pngData = pngBox.waitForPNGData()
            let eagerTIFFData = fallbackEagerTIFFIfNeeded(
                pngData: pngData,
                image: image,
                scale: safeScale,
                allowLazyTIFF: allowLazyTIFF
            )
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
            scheduleTransientProbeGuard(
                writtenChangeCount: writtenChangeCount,
                image: image,
                scale: safeScale,
                allowLazyTIFF: allowLazyTIFF,
                pngBox: pngBox,
                on: pasteboard
            )
            return true
        }

        // Isolated non-general pasteboard path: materialize synchronously using fast Level 1 PNG.
        let pngData = encode(
            image: image,
            format: .png,
            jpegQuality: 1.0,
            scale: safeScale,
            pngPreset: .fastClipboard
        )
        let eagerTIFFData = fallbackEagerTIFFIfNeeded(
            pngData: pngData,
            image: image,
            scale: safeScale,
            allowLazyTIFF: allowLazyTIFF
        )
        guard pngData != nil || eagerTIFFData != nil else { return false }

        return writeVerifiedImageData(
            pngData: pngData,
            eagerTIFFData: eagerTIFFData,
            lazyTIFFSource: (pngData != nil && allowLazyTIFF) ? (image: image, scale: safeScale) : nil,
            fallbackImage: image,
            scale: safeScale,
            to: pasteboard
        ) != nil
    }

    /// Copies `image` to `pasteboard` via the instant Level 1 promise path and asynchronously
    /// dispatches compact Level 6 auto-archiving onto `archiveQueue` when enabled in `config`.
    /// Both operations execute off `@MainActor` while preserving fast clipboard latency and
    /// ~54% smaller disk archives.
    @MainActor
    @discardableResult
    public static func copyToClipboardAndAutoArchiveIfEnabled(
        image: CGImage,
        scale: Double = 1.0,
        config: ShotConfig,
        appName: String?,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        let copied = copyToClipboard(image: image, scale: scale, to: pasteboard)
        autoArchiveInBackgroundIfEnabled(
            image: image,
            config: config,
            appName: appName,
            scale: scale
        )
        return copied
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
            activeClipboardPromise = nil
        }
        let changeCount = pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return false }
        return pasteboard.changeCount == changeCount
            && pasteboard.availableType(from: [.string]) != nil
    }

    private static func fallbackEagerTIFFIfNeeded(
        pngData: Data?,
        image: CGImage,
        scale: Double,
        allowLazyTIFF: Bool
    ) -> Data? {
        guard pngData == nil && allowLazyTIFF else { return nil }
        return encode(image: image, format: .tiff, jpegQuality: 1.0, scale: scale, compressTIFF: true)
            ?? NSBitmapImageRep(cgImage: image).tiffRepresentation(using: .lzw, factor: 1.0)
            ?? NSBitmapImageRep(cgImage: image).tiffRepresentation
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
        image: CGImage,
        scale: Double,
        allowLazyTIFF: Bool,
        pngBox: SpeculativePNGBox,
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
                    reassertImageClipboard(
                        image: image,
                        scale: scale,
                        allowLazyTIFF: allowLazyTIFF,
                        pngBox: pngBox,
                        on: pasteboard
                    )
                }
                // Stop after observing the first external mutation (at most one re-assertion; never loop).
                return
            }
        }
    }

    /// Re-asserts a copied image onto `pasteboard` after a transient external probe overwrite,
    /// reusing the already-started `SpeculativePNGBox` without re-encoding.
    @MainActor
    private static func reassertImageClipboard(
        image: CGImage,
        scale: Double,
        allowLazyTIFF: Bool,
        pngBox: SpeculativePNGBox,
        on pasteboard: NSPasteboard
    ) {
        let ready = pngBox.completedDataIfReady()
        if ready.isReady {
            let pngData = ready.data
            let eagerTIFFData = fallbackEagerTIFFIfNeeded(
                pngData: pngData,
                image: image,
                scale: scale,
                allowLazyTIFF: allowLazyTIFF
            )
            activeClipboardPromise = nil
            _ = writeVerifiedImageData(
                pngData: pngData,
                eagerTIFFData: eagerTIFFData,
                lazyTIFFSource: (pngData != nil && allowLazyTIFF) ? (image: image, scale: scale) : nil,
                fallbackImage: image,
                scale: scale,
                to: pasteboard
            )
            return
        }

        // Background encode is still in flight (<15ms): re-assert via a fresh promise provider
        // sharing the exact same `SpeculativePNGBox`.
        let provider = PromiseImagePasteboardProvider(
            image: image,
            scale: scale,
            allowTIFF: allowLazyTIFF,
            pngBox: pngBox
        )
        let promisedTypes: [NSPasteboard.PasteboardType] = allowLazyTIFF ? [.png, .tiff] : [.png]
        let reassertChangeCount = pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: promisedTypes)
        if pasteboard.writeObjects([item]),
           verifyImageWrite(on: pasteboard, expectedChangeCount: reassertChangeCount) {
            activeClipboardPromise = ActiveClipboardPromise(
                provider: provider,
                expectedChangeCount: reassertChangeCount
            )
            return
        }

        let pngData = pngBox.waitForPNGData()
        let eagerTIFFData = fallbackEagerTIFFIfNeeded(
            pngData: pngData,
            image: image,
            scale: scale,
            allowLazyTIFF: allowLazyTIFF
        )
        activeClipboardPromise = nil
        _ = writeVerifiedImageData(
            pngData: pngData,
            eagerTIFFData: eagerTIFFData,
            lazyTIFFSource: (pngData != nil && allowLazyTIFF) ? (image: image, scale: scale) : nil,
            fallbackImage: image,
            scale: scale,
            to: pasteboard
        )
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

    /// Encodes `image` into `.png`, `.jpeg`, or `.tiff` bytes.
    ///
    /// For `.png`, uses `ParallelPNGEncoder` (8-core RFC 2083 lossless encoder with `sRGB` / `iCCP`
    /// profile fidelity and Retina `pHYs` DPI) with automatic fallback to `ImageIO` (`CGImageDestination`)
    /// for HDR (>8bpc) or non-RGB images.
    public static func encode(
        image: CGImage,
        format: ImageExportFormat,
        jpegQuality: Double,
        scale: Double = 1.0,
        compressTIFF: Bool = false,
        pngPreset: PNGCompressionPreset = .compactArchive
    ) -> Data? {
        guard image.width > 0, image.height > 0 else { return nil }

        let safeScale = scale > 0 ? scale : 1.0
        if format == .png,
           let parallelPNG = ParallelPNGEncoder.encode(image: image, preset: pngPreset, scale: safeScale) {
            return parallelPNG
        }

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
    /// Uses `.compactArchive` (8-core Level 6) for PNG output.
    public static func saveImage(
        _ image: CGImage,
        to url: URL,
        format: ImageExportFormat,
        jpegQuality: Double,
        scale: Double = 1.0
    ) throws {
        guard let data = encode(
            image: image,
            format: format,
            jpegQuality: jpegQuality,
            scale: scale,
            pngPreset: .compactArchive
        ) else {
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
        parentWindow: NSWindow? = nil,
        scale: Double = 1.0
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
            try saveImage(
                image,
                to: destinationURL,
                format: resolvedFormat,
                jpegQuality: jpegQuality,
                scale: scale
            )
            return destinationURL
        } catch {
            return nil
        }
    }

    /// Dispatches `autoArchiveIfEnabled(image:config:appName:scale:)` asynchronously onto a dedicated
    /// `.utility` serial queue so disk encoding (8-core Level 6 `.compactArchive` for PNG) and atomic
    /// file I/O never stall `@MainActor`, toast feedback, or app reactivation after clipboard copy.
    public static func autoArchiveInBackgroundIfEnabled(
        image: CGImage,
        config: ShotConfig,
        appName: String?,
        scale: Double = 1.0
    ) {
        guard config.autoArchiveEnabled, image.width > 0, image.height > 0 else {
            return
        }
        archiveQueue.async {
            _ = autoArchiveIfEnabled(image: image, config: config, appName: appName, scale: scale)
        }
    }

    /// Atomically archives `image` to `config.autoArchiveDirectory` when `config.autoArchiveEnabled == true`.
    /// Safely expands `~`, creates directories if needed, resolves `FileNameTemplate`, and avoids overwriting collisions.
    public static func autoArchiveIfEnabled(
        image: CGImage,
        config: ShotConfig,
        appName: String?,
        scale: Double = 1.0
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
            try saveImage(
                image,
                to: targetURL,
                format: config.exportFormat,
                jpegQuality: config.jpegQuality,
                scale: scale
            )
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
