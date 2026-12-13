import CoreGraphics
import Foundation
import Vision

/// Keep feature prints in this task only. Video candidates supply a poster, never a stream.
enum VisualRanker {
    struct Result: Sendable {
        let index: Int
        let distance: Float
    }

    @concurrent
    static func rank(reference: URL, candidates: [URL],
                     load: @Sendable (URL) async -> CGImage?) async throws -> [Result] {
        try Task.checkCancellation()
        guard let source = await load(reference), let base = try feature(source) else {
            throw URLError(.cannotDecodeContentData)
        }
        var scores: [Result] = []
        for (index, url) in candidates.enumerated() {
            try Task.checkCancellation()
            guard let image = await load(url), let print = try? feature(image) else { continue }
            var distance: Float = 0
            do { try base.computeDistance(&distance, to: print) } catch { continue }
            if distance.isFinite { scores.append(Result(index: index, distance: distance)) }
        }
        return scores.sorted { ($0.distance, $0.index) < ($1.distance, $1.index) }
    }

    private static func feature(_ image: CGImage) throws -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFit
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.first as? VNFeaturePrintObservation
    }
}
