import CoreGraphics
import CoreML
import Foundation
import VelaShotCore
import Vision

/// Structured output from pure-local Apple Vision offline OCR and QR code recognition.
public struct OCRRecognitionResult: Equatable, Sendable {
    public let fullText: String
    public let lineCount: Int
    public let qrPayloads: [String]
    public let elapsedMs: Int

    public init(
        fullText: String,
        lineCount: Int,
        qrPayloads: [String],
        elapsedMs: Int
    ) {
        self.fullText = fullText
        self.lineCount = max(0, lineCount)
        self.qrPayloads = qrPayloads
        self.elapsedMs = max(0, elapsedMs)
    }

    /// Unified clipboard-ready text combining recognized OCR lines and any non-duplicate QR payloads.
    public var combinedClipboardText: String {
        let trimmedText = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraQRPayloads = qrPayloads
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !trimmedText.contains($0) }

        if trimmedText.isEmpty {
            return extraQRPayloads.joined(separator: "\n")
        }
        if extraQRPayloads.isEmpty {
            return trimmedText
        }
        return trimmedText + "\n" + extraQRPayloads.joined(separator: "\n")
    }

    /// True when neither recognizable text nor QR code payloads were detected.
    public var isEmpty: Bool {
        fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && qrPayloads.isEmpty
    }

    /// Returns the first valid `http`/`https` URL found in detected QR payloads, if any.
    public var firstQRURL: URL? {
        for payload in qrPayloads {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil else {
                continue
            }
            return url
        }
        return nil
    }
}

/// Pure on-device Apple Vision text & QR recognition service.
/// PRIVACY INVARIANT: Never writes captured images, recognized text, or QR payloads to disk or logs.
public enum VisionOCRService {
    private static let recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    private static let maxConcurrentTileWorkers = 2

    private static let prewarmState = PrewarmState()
    private static let tileWorkerQueue = DispatchQueue(
        label: "app.velacloud.velashot.ocr.tiles",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private final class PrewarmState: @unchecked Sendable {
        private let lock = NSLock()
        private var hasClaimed = false
        private var hasCompleted = false

        func claimOnce() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if hasClaimed {
                return false
            }
            hasClaimed = true
            return true
        }

        var isWarmed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return hasCompleted
        }

        func markCompleted() {
            lock.lock()
            hasClaimed = true
            hasCompleted = true
            lock.unlock()
        }
    }

    private final class TileAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var fragmentsByTile: [[OCRLineFragment]]
        private var qrsByTile: [[String]]
        private var firstError: Error?

        init(tileCount: Int) {
            self.fragmentsByTile = Array(repeating: [], count: tileCount)
            self.qrsByTile = Array(repeating: [], count: tileCount)
        }

        func record(tileIndex: Int, fragments: [OCRLineFragment], qrPayloads: [String]) {
            lock.lock()
            if tileIndex >= 0 && tileIndex < fragmentsByTile.count {
                fragmentsByTile[tileIndex] = fragments
                qrsByTile[tileIndex] = qrPayloads
            }
            lock.unlock()
        }

        func recordError(_ error: Error) {
            lock.lock()
            if firstError == nil {
                firstError = error
            }
            lock.unlock()
        }

        func snapshot() -> (fragments: [OCRLineFragment], qrPayloads: [String], firstError: Error?) {
            lock.lock()
            defer { lock.unlock() }

            var allFragments: [OCRLineFragment] = []
            for tileFragments in fragmentsByTile {
                allFragments.append(contentsOf: tileFragments)
            }

            var seenQR = Set<String>()
            var orderedQRs: [String] = []
            for tileQRs in qrsByTile {
                for payload in tileQRs where seenQR.insert(payload).inserted {
                    orderedQRs.append(payload)
                }
            }

            return (allFragments, orderedQRs, firstError)
        }
    }

    /// Lazily warms Vision's ANE / Espresso text-recognition compilation cache at `.background` QoS
    /// at most once per process. Safe to call repeatedly from any thread; does not block UI or
    /// hold memory until OCR is triggered or prewarmed on demand.
    public static func prewarmIfNeeded(logger: MemoryLogRing? = nil) {
        guard prewarmState.claimOnce() else { return }

        DispatchQueue.global(qos: .background).async {
            autoreleasepool {
                let startTime = CFAbsoluteTimeGetCurrent()
                guard let blankImage = makeBlankPrewarmImage() else { return }
                let request = makeTextRecognitionRequest()
                let handler = VNImageRequestHandler(cgImage: blankImage, options: [:])
                if (try? handler.perform([request])) != nil {
                    prewarmState.markCompleted()
                }
                let elapsedMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded()))
                logger?.info("Offline Vision OCR prewarmed: elapsedMs=\(elapsedMs)", category: "ocr")
            }
        }
    }

    /// Performs accurate multilingual OCR (Simplified/Traditional Chinese + English + auto-detection)
    /// and QR barcode detection off the main thread.
    ///
    /// Normal screenshots run in a single Vision pass. Tall scrolling screenshots (including captures
    /// exceeding Vision's 16,384 px texture ceiling) are automatically partitioned into overlapping
    /// horizontal bands via `OCRTilePlanner`, processed with bounded 2-worker ANE concurrency, and
    /// merged with seam-overlap deduplication.
    public static func recognize(
        cgImage: CGImage,
        logger: MemoryLogRing? = nil
    ) async throws -> OCRRecognitionResult {
        guard cgImage.width > 0, cgImage.height > 0 else {
            return OCRRecognitionResult(fullText: "", lineCount: 0, qrPayloads: [], elapsedMs: 0)
        }

        // Running actual OCR already warms Vision; skip any redundant background prewarm afterwards.
        _ = prewarmState.claimOnce()

        let bands = OCRTilePlanner.planBands(imageWidth: cgImage.width, imageHeight: cgImage.height)
        guard !bands.isEmpty else {
            return OCRRecognitionResult(fullText: "", lineCount: 0, qrPayloads: [], elapsedMs: 0)
        }

        let (result, tileCount): (OCRRecognitionResult, Int) = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let startTime = CFAbsoluteTimeGetCurrent()
                    let recognized: OCRRecognitionResult
                    if bands.count == 1 {
                        recognized = try recognizeSinglePass(cgImage: cgImage, startTime: startTime)
                    } else {
                        recognized = try recognizeTiled(cgImage: cgImage, bands: bands, startTime: startTime)
                    }
                    continuation.resume(returning: (recognized, bands.count))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        // Log strictly redacted metadata (counts, tile count & timing only — never OCR text or QR content).
        logger?.info(
            "Offline Vision OCR completed: lines=\(result.lineCount), qrCount=\(result.qrPayloads.count), tiles=\(tileCount), elapsedMs=\(result.elapsedMs)",
            category: "ocr"
        )
        return result
    }

    // MARK: - Private Recognition Paths

    private static func makeTextRecognitionRequest() -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = recognitionLanguages
        request.automaticallyDetectsLanguage = true
        return request
    }

    private static func makeBarcodeDetectionRequest() -> VNDetectBarcodesRequest {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        return request
    }

    private static func performVisionRequests(
        on cgImage: CGImage
    ) throws -> (textObservations: [VNRecognizedTextObservation], barcodeObservations: [VNBarcodeObservation]) {
        let textRequest = makeTextRecognitionRequest()
        let barcodeRequest = makeBarcodeDetectionRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([textRequest, barcodeRequest])
            prewarmState.markCompleted()
            return (textRequest.results ?? [], barcodeRequest.results ?? [])
        } catch {
            // Isolate text recognition from barcode failures and fall back to GPU/CPU if ANE/E5RT fails.
            let retryText = makeTextRecognitionRequest()
            if let fallbackDevice = fallbackNonANEDevice(for: retryText) {
                retryText.setComputeDevice(fallbackDevice, for: .main)
            }
            let retryHandler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try retryHandler.perform([retryText])
            prewarmState.markCompleted()

            let retryBarcode = makeBarcodeDetectionRequest()
            try? retryHandler.perform([retryBarcode])
            return (retryText.results ?? [], retryBarcode.results ?? [])
        }
    }

    private static func fallbackNonANEDevice(for request: VNRequest) -> MLComputeDevice? {
        guard let stageDevices = try? request.supportedComputeStageDevices,
              let mainDevices = stageDevices[.main] else {
            return nil
        }
        if let gpu = mainDevices.first(where: {
            if case .gpu = $0 { return true }
            return false
        }) {
            return gpu
        }
        return mainDevices.first(where: {
            if case .cpu = $0 { return true }
            return false
        })
    }

    private static func recognizeSinglePass(
        cgImage: CGImage,
        startTime: CFAbsoluteTime
    ) throws -> OCRRecognitionResult {
        return try autoreleasepool {
            let (textObservations, barcodeObservations) = try performVisionRequests(on: cgImage)
            var lines: [String] = []
            lines.reserveCapacity(textObservations.count)
            for observation in textObservations {
                if let candidate = observation.topCandidates(1).first?.string, !candidate.isEmpty {
                    lines.append(candidate)
                }
            }

            var seenQR = Set<String>()
            var qrPayloads: [String] = []
            for observation in barcodeObservations {
                if let payload = observation.payloadStringValue,
                   !payload.isEmpty,
                   seenQR.insert(payload).inserted {
                    qrPayloads.append(payload)
                }
            }

            let elapsedMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded()))
            return OCRRecognitionResult(
                fullText: lines.joined(separator: "\n"),
                lineCount: lines.count,
                qrPayloads: qrPayloads,
                elapsedMs: elapsedMs
            )
        }
    }

    private static func recognizeBand(
        cgImage: CGImage,
        band: OCRTileBand,
        imageWidth: Int,
        accumulator: TileAccumulator
    ) {
        autoreleasepool {
            let cropRect = CGRect(
                x: 0,
                y: band.yStart,
                width: imageWidth,
                height: band.height
            )
            guard let cropped = cgImage.cropping(to: cropRect) else {
                return
            }

            let textObservations: [VNRecognizedTextObservation]
            let barcodeObservations: [VNBarcodeObservation]
            do {
                (textObservations, barcodeObservations) = try performVisionRequests(on: cropped)
            } catch {
                accumulator.recordError(error)
                return
            }

            let bandWidth = Double(cropped.width)
            let bandHeight = Double(cropped.height)
            let yOffset = Double(band.yStart)

            var fragments: [OCRLineFragment] = []
            fragments.reserveCapacity(textObservations.count)
            for observation in textObservations {
                guard let candidate = observation.topCandidates(1).first?.string,
                      !candidate.isEmpty else {
                    continue
                }
                // Convert Vision normalized bottom-left coordinates into global top-left pixel coordinates.
                let box = observation.boundingBox
                let globalMinY = yOffset + (1.0 - Double(box.maxY)) * bandHeight
                let globalMaxY = yOffset + (1.0 - Double(box.minY)) * bandHeight
                let globalMinX = Double(box.minX) * bandWidth
                let globalMaxX = Double(box.maxX) * bandWidth
                fragments.append(
                    OCRLineFragment(
                        text: candidate,
                        tileIndex: band.index,
                        globalMinY: globalMinY,
                        globalMaxY: globalMaxY,
                        globalMinX: globalMinX,
                        globalMaxX: globalMaxX
                    )
                )
            }

            var tileQRs: [String] = []
            for observation in barcodeObservations {
                if let payload = observation.payloadStringValue, !payload.isEmpty {
                    tileQRs.append(payload)
                }
            }

            accumulator.record(
                tileIndex: band.index,
                fragments: fragments,
                qrPayloads: tileQRs
            )
        }
    }

    private static func recognizeTiled(
        cgImage: CGImage,
        bands: [OCRTileBand],
        startTime: CFAbsoluteTime
    ) throws -> OCRRecognitionResult {
        let accumulator = TileAccumulator(tileCount: bands.count)
        let imageWidth = cgImage.width

        // Serialize the first band on a cold process so two concurrent workers never race
        // inside Apple's ANE/E5RT one-time compilation cache; once warm, fan out all remaining bands.
        var startIndex = 0
        if !prewarmState.isWarmed, let firstBand = bands.first {
            recognizeBand(
                cgImage: cgImage,
                band: firstBand,
                imageWidth: imageWidth,
                accumulator: accumulator
            )
            startIndex = 1
        }

        if startIndex < bands.count {
            let semaphore = DispatchSemaphore(value: maxConcurrentTileWorkers)
            let group = DispatchGroup()

            for band in bands[startIndex...] {
                group.enter()
                tileWorkerQueue.async {
                    semaphore.wait()
                    defer {
                        semaphore.signal()
                        group.leave()
                    }
                    recognizeBand(
                        cgImage: cgImage,
                        band: band,
                        imageWidth: imageWidth,
                        accumulator: accumulator
                    )
                }
            }

            group.wait()
        }

        let snapshot = accumulator.snapshot()
        if let firstError = snapshot.firstError,
           snapshot.fragments.isEmpty,
           snapshot.qrPayloads.isEmpty {
            throw firstError
        }

        let mergedLines = OCRTilePlanner.mergeAndDeduplicate(snapshot.fragments)
        let elapsedMs = max(0, Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded()))
        return OCRRecognitionResult(
            fullText: mergedLines.joined(separator: "\n"),
            lineCount: mergedLines.count,
            qrPayloads: snapshot.qrPayloads,
            elapsedMs: elapsedMs
        )
    }

    private static func makeBlankPrewarmImage() -> CGImage? {
        let width = 64
        let height = 64
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}
