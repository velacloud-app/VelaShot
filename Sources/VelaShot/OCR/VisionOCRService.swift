import CoreGraphics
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
    /// Performs accurate multilingual OCR (Simplified/Traditional Chinese + English + auto-detection)
    /// and QR barcode detection concurrently in one off-main-thread Vision pass.
    public static func recognize(
        cgImage: CGImage,
        logger: MemoryLogRing? = nil
    ) async throws -> OCRRecognitionResult {
        guard cgImage.width > 0, cgImage.height > 0 else {
            return OCRRecognitionResult(fullText: "", lineCount: 0, qrPayloads: [], elapsedMs: 0)
        }

        let result = try await Task.detached(priority: .userInitiated) { () throws -> OCRRecognitionResult in
            let startTime = CFAbsoluteTimeGetCurrent()

            let textRequest = VNRecognizeTextRequest()
            textRequest.recognitionLevel = .accurate
            textRequest.usesLanguageCorrection = true
            textRequest.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            textRequest.automaticallyDetectsLanguage = true

            let barcodeRequest = VNDetectBarcodesRequest()
            barcodeRequest.symbologies = [.qr]

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([textRequest, barcodeRequest])

            let textObservations = textRequest.results ?? []
            var lines: [String] = []
            lines.reserveCapacity(textObservations.count)
            for observation in textObservations {
                if let candidate = observation.topCandidates(1).first?.string, !candidate.isEmpty {
                    lines.append(candidate)
                }
            }

            let barcodeObservations = barcodeRequest.results ?? []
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
        }.value

        // Log strictly redacted metadata (counts & timing only — never OCR text or QR payload content).
        logger?.info(
            "Offline Vision OCR completed: lines=\(result.lineCount), qrCount=\(result.qrPayloads.count), elapsedMs=\(result.elapsedMs)",
            category: "ocr"
        )
        return result
    }
}
