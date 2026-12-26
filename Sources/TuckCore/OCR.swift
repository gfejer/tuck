import CoreGraphics
import ImageIO
import Vision

/// Vision OCR. Hungarian is not supported: it mangles ő/ű (see docs/architecture.md).
/// `RecognizeDocumentsRequest` gives the same result in the same time, so we stay with `RecognizeTextRequest`.
enum OCR {
    static func recognize(_ img: CGImage, orientation: CGImagePropertyOrientation = .up) async throws -> String {
        var req = RecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        let obs = try await req.perform(on: img, orientation: orientation)
        return obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
