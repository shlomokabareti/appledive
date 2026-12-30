import Foundation
import Vision
import CoreGraphics
import ImageIO

/// On-device text recognition via the Vision framework — deterministic,
/// ~milliseconds, no model quota. Complements `fm` (which understands
/// semantics; OCR just reads pixels).
enum OCR {

    struct Line: Sendable {
        /// Pixel coords in the source image, top-left origin.
        var x: Double
        var y: Double
        var w: Double
        var h: Double
        var text: String
        var confidence: Float
    }

    static func recognize(pngAt path: String) throws -> [Line] {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DesktopError.spawnFailed("OCR: unreadable image at \(path)")
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        let pw = Double(cgImage.width)
        let ph = Double(cgImage.height)
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            // Vision boundingBox: normalized, bottom-left origin.
            let b = observation.boundingBox
            return Line(
                x: b.origin.x * pw,
                y: (1.0 - b.origin.y - b.height) * ph,
                w: b.width * pw,
                h: b.height * ph,
                text: candidate.string,
                confidence: candidate.confidence
            )
        }
    }
}
