import CoreGraphics
import CoreML
import Foundation
import Vision

/// One thing the model found in a camera frame.
struct Detection: Identifiable, Equatable {
    let id: Int
    let label: String
    let confidence: Float
    /// Position in the picture, 0...1, with the origin at the top left.
    let box: CGRect
}

/// Finds objects in camera frames with YOLOv3 Tiny (80 everyday things, from the COCO set),
/// on the phone itself. Runs on its own queue, one frame at a time.
final class ObjectDetector: @unchecked Sendable {
    private let queue = DispatchQueue(label: "camera.detect", qos: .userInitiated)
    private var request: VNCoreMLRequest?
    private var loadFailed = false
    private var busy = false            // only touched on `queue`

    static let minimumConfidence: Float = 0.5
    static let maximumObjects = 12

    /// Looks for objects in a JPEG frame, unless it's still working on the last one: then this
    /// frame is skipped, so results never fall behind the picture.
    func detect(_ jpeg: Data, completion: @escaping @Sendable ([Detection]) -> Void) {
        queue.async { [self] in
            guard !busy, let request = loadedRequest() else { return }
            busy = true
            defer { busy = false }

            let handler = VNImageRequestHandler(data: jpeg, orientation: .up)
            do {
                try handler.perform([request])
            } catch {
                return
            }
            let observations = (request.results as? [VNRecognizedObjectObservation]) ?? []
            let found = observations
                .compactMap { observation -> (String, Float, CGRect)? in
                    guard let best = observation.labels.first, best.confidence >= Self.minimumConfidence else { return nil }
                    // Vision puts the origin at the bottom left. SwiftUI wants the top left.
                    let b = observation.boundingBox
                    return (best.identifier, best.confidence, CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
                }
                .sorted { $0.1 > $1.1 }
                .prefix(Self.maximumObjects)
                .enumerated()
                .map { Detection(id: $0.offset, label: $0.element.0, confidence: $0.element.1, box: $0.element.2) }
            completion(found)
        }
    }

    private func loadedRequest() -> VNCoreMLRequest? {
        if let request { return request }
        guard !loadFailed else { return nil }
        do {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .all   // the Neural Engine, when there is one
            let model = try VNCoreMLModel(for: YOLOv3Tiny(configuration: configuration).model)
            // The model drops anything under its own threshold before Vision sees it, and that
            // threshold (on the raw score) is too strict for this small, dim camera: a clear
            // person scored 0.23 raw and was thrown away. Vision rescales what's left, and
            // minimumConfidence below then does the real filtering.
            model.featureProvider = try MLDictionaryFeatureProvider(dictionary: [
                "confidenceThreshold": 0.15,
                "iouThreshold": 0.45,
            ])
            let request = VNCoreMLRequest(model: model)
            // The model wants a square picture. Stretching keeps the whole frame in view,
            // and Vision maps the boxes back onto the original picture.
            request.imageCropAndScaleOption = .scaleFill
            self.request = request
            return request
        } catch {
            loadFailed = true
            return nil
        }
    }
}
