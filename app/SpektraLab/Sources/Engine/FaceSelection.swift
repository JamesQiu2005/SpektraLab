//  FaceSelection.swift — the People menu's whole faces, in the same top-left S
//  as SubjectFinder. A face is a region of this frame, never an identity.
//
//  The trial ships a separately licensed Core ML conversion of Google's
//  MediaPipe Selfie Multiclass v1. Its face channel is an edge guide inside
//  ONE landmark contour. The segmentation alone cannot separate neighbours.
//  No network, model download, library-wide index or automatic redetection.

import CoreGraphics
import CoreML
import Foundation
import Vision

/// The detector's confidence isn't a calibrated probability of a good
/// selection. Require independent pixel support, then enough pixels and
/// reliable landmarks before offering any fine-grained options.
enum PortraitConfidence {
    case reject, wholeFace, regions

    static func evaluate(landmarks: Float, faceWidth: CGFloat, overlap: Double, resolved: Bool) -> Self {
        guard landmarks.isFinite, landmarks >= 0.68, faceWidth.isFinite, faceWidth >= 12,
              overlap.isFinite, overlap >= 0.36 else { return .reject }
        guard resolved, landmarks >= 0.82, faceWidth >= 60, overlap >= 0.64 else { return .wholeFace }
        return .regions
    }
}

/// All points are transient source pixels. Only the chosen coverage and a
/// normalized rectangle for re-finding go to disk.
struct PortraitFeatures: Sendable {
    var jaw: [CGPoint]
    var confidence: Float = 1
    var corroborated = false
    var yaw: Double = 0
    struct Eye: Sendable {
        var contour, brow: [CGPoint]
        var pupil: CGPoint?
    }
    var eyes: [Eye] = []
    var lips: [CGPoint] = []
    var mouth: [CGPoint] = []
    var resolved: Bool {
        abs(yaw) <= 0.8 && eyes.count == 2 && eyes.allSatisfy { $0.contour.count >= 5 } && lips.count >= 6
    }
}

enum FaceSelection {
    /// No Release resource or external search paths. The model's own notice
    /// and licence come with the explicitly assembled trial bundle.
    static var trialModel: URL? {
        #if DEBUG
        return Bundle.main.url(forResource: "FaceMatte", withExtension: "mlmodelc")
        #else
        return nil
        #endif
    }

    private struct Candidate {
        var features: PortraitFeatures
        var box: CGRect
        var score: Float
        var full: Bool

        func distance(_ other: Candidate) -> CGFloat {
            hypot(box.midX - other.box.midX, box.midY - other.box.midY) / max(box.width, other.box.width)
        }
    }

    /// A small turned face can be below the full-frame detector's scale.
    /// Overlap the tiles so a face near a join is seen whole at least once.
    /// Crop coordinates are translated back to S before comparing detections.
    static func contours(_ image: CGImage) throws -> [PortraitFeatures] {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        func observe(_ picture: CGImage, origin: CGPoint, full: Bool) throws -> [Candidate] {
            let request = VNDetectFaceLandmarksRequest()
            request.revision = VNDetectFaceLandmarksRequestRevision3
            try VNImageRequestHandler(cgImage: picture, options: [:]).perform([request])
            let size = CGSize(width: picture.width, height: picture.height)
            return (request.results ?? []).compactMap { face in
                guard let landmarks = face.landmarks, let contour = landmarks.faceContour else { return nil }
                let b = face.boundingBox
                let box = CGRect(x: origin.x + b.minX * size.width, y: origin.y + (1 - b.maxY) * size.height,
                                 width: b.width * size.width, height: b.height * size.height)
                guard !box.isEmpty, box.width >= 8, box.height >= 8,
                      full || (box.width < min(size.width, size.height) * 0.6 &&
                               box.minX > origin.x && box.minY > origin.y &&
                               box.maxX < origin.x + size.width && box.maxY < origin.y + size.height) else { return nil }
                func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                    guard let region else { return [] }
                    let result = region.pointsInImage(imageSize: size).map {
                        CGPoint(x: $0.x + origin.x, y: size.height - $0.y + origin.y)
                    }
                    return result.allSatisfy { $0.x.isFinite && $0.y.isFinite } ? result : []
                }
                let eyes = [PortraitFeatures.Eye(contour: points(landmarks.leftEye), brow: points(landmarks.leftEyebrow),
                                                 pupil: points(landmarks.leftPupil).first),
                            PortraitFeatures.Eye(contour: points(landmarks.rightEye), brow: points(landmarks.rightEyebrow),
                                                 pupil: points(landmarks.rightPupil).first)]
                let features = PortraitFeatures(jaw: points(contour), confidence: landmarks.confidence,
                                                yaw: face.yaw?.doubleValue ?? 0, eyes: eyes,
                                                lips: points(landmarks.outerLips), mouth: points(landmarks.innerLips))
                return Candidate(features: features, box: box, score: landmarks.confidence, full: full)
            }
        }
        var results = try observe(image, origin: .zero, full: true)
        if min(w, h) >= 192 {
            for x in [0.0, 0.4] {
                for y in [0.0, 0.4] {
                    try Task.checkCancellation()
                    let r = CGRect(x: w * x, y: h * y, width: w * 0.6, height: h * 0.6).integral
                    guard let tile = image.cropping(to: r) else { continue }
                    // A failed extra tile cannot invalidate an intact full-frame request.
                    if let extra = try? observe(tile, origin: r.origin, full: false) { results += extra }
                }
            }
        }
        // Prefer an observation supported at both scales, then the original
        // full frame. A weak partial observation at a cheek can otherwise
        // become a second entry over the same face in dense groups.
        let ranked = results.map { c in
            (candidate: c, supported: results.contains { $0.full != c.full && c.distance($0) < 0.30 })
        }.sorted { a, b in
            if a.supported != b.supported { return a.supported }
            if a.candidate.full != b.candidate.full { return a.candidate.full }
            return a.candidate.score > b.candidate.score
        }
        var kept: [Candidate] = []
        for (candidate, supported) in ranked {
            let duplicate = kept.contains { other in
                let d = candidate.distance(other)
                return d < 0.36 || (!supported && d < 0.65 && candidate.score < other.score &&
                                    candidate.box.width < other.box.width * 0.90)
            }
            if !duplicate {
                var item = candidate
                item.features.corroborated = supported
                kept.append(item)
            }
        }
        // An ambiguous close-up may occupy almost the entire picture.
        // Tiling cannot confirm it, and a body matte filling the image is
        // little evidence. Ask the newer rectangle detector to confirm the
        // same area. Never use its rectangle as a mask.
        func needsCheck(_ c: Candidate) -> Bool {
            !c.features.corroborated && c.score < 0.82 && c.box.width >= min(w, h) * 0.60
        }
        if kept.contains(where: needsCheck) {
            let request = VNDetectFaceRectanglesRequest()
            request.revision = VNDetectFaceRectanglesRequestRevision3
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let confirmations = (request.results ?? []).filter { $0.confidence >= 0.80 }.map { observation in
                let b = observation.boundingBox
                return CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h)
            }
            kept.removeAll { c in
                needsCheck(c) && !confirmations.contains { other in
                    let common = c.box.intersection(other)
                    return !common.isEmpty && common.width * common.height >
                        0.50 * max(c.box.width * c.box.height, other.width * other.height)
                }
            }
        }
        return kept.map(\.features)
    }

    /// No ordinal fallback. A missing face in a group must not make "Find
    /// Again" choose the next face from the left. Require one unambiguous
    /// same-place match, allowing for a change in lens correction.
    static func match(_ previous: MaskRect?, in faces: [PeopleResult.Person], person: Bool = false) -> FoundResult? {
        guard let previous, let old = previous.rectInS else { return nil }
        var best: FoundResult?, first = 0.0, second = 0.0
        for item in faces {
            let mask = item.found.mask
            guard person ? mask.detector == SubjectFinder.personDetector : mask.isFace,
                  let box = item.found.box?.rectInS else { continue }
            let common = old.intersection(box)
            guard !common.isEmpty else { continue }
            let intersection = common.width * common.height
            let iou = intersection / (old.width * old.height + box.width * box.height - intersection)
            if iou > first {
                best = item.found
                second = first
                first = iou
            } else { second = max(second, iou) }
        }
        return first >= 0.45 && first - second >= 0.16 ? best : nil
    }
}

private extension MaskRect {
    var rectInS: CGRect? {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0,
              x >= 0, y >= 0, x + width <= 1.000001, y + height <= 1.000001 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// One lazy model per SubjectFinder, used in its actor, never on the main
/// thread. Only one 256-square prediction and one output plane being filled
/// at a time, independent of the number of other people in the frame.
final class FaceMatteModel {
    enum Failure: Error { case image, layout, scores }
    let model: MLModel
    static let side = 256

    init(url: URL) throws {
        let config = MLModelConfiguration()
        // A fresh Catalyst bundle spent ~2.6 s building MPS pipelines on
        // the first 256² prediction and retained ~150 MiB more after People.
        // Keep the canvas GPU free. The float32 trial graph uses CPU here
        // (~21 ms warm) and permits the Neural Engine where supported.
        // The 16-photo check kept all 50 face masks identical at alpha >= 128.
        config.computeUnits = .cpuAndNeuralEngine
        model = try MLModel(contentsOf: url, configuration: config)
    }

    struct Prediction {
        var crop: CGRect
        var alpha: [Float]

        /// S pixel centres to the 256-square model's pixel centres.
        func value(x: CGFloat, y: CGFloat) -> Float {
            let n = FaceMatteModel.side
            let px = (x - crop.minX) / crop.width * CGFloat(n) - 0.5
            let py = (y - crop.minY) / crop.height * CGFloat(n) - 0.5
            guard px >= -0.5, py >= -0.5, px <= CGFloat(n) - 0.5, py <= CGFloat(n) - 0.5 else { return 0 }
            let ox = max(0, Int(px)), oy = max(0, Int(py))
            let ax = Float(max(0, px - CGFloat(ox))), ay = Float(max(0, py - CGFloat(oy)))
            let x1 = min(n - 1, ox + 1), y1 = min(n - 1, oy + 1)
            let top = alpha[oy * n + ox] * (1 - ax) + alpha[oy * n + x1] * ax
            let bottom = alpha[y1 * n + ox] * (1 - ax) + alpha[y1 * n + x1] * ax
            return top * (1 - ay) + bottom * ay
        }
    }

    /// Include the head, collar and surrounding context. Move the crop back
    /// into the picture near a frame edge, never reflect a second face into it.
    func predict(_ image: CGImage, jaw: [CGPoint]) throws -> Prediction {
        guard let a = jaw.first, let b = jaw.last, jaw.count >= 5 else { throw Failure.image }
        let chin = jaw[jaw.count / 2]
        let side = 2.6 * hypot(a.x - b.x, a.y - b.y)
        let cx = 0.36 * (a.x + b.x) + 0.28 * chin.x, cy = 0.36 * (a.y + b.y) + 0.28 * chin.y
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let crop = CGRect(x: max(0, min(w - side, cx - side / 2)), y: max(0, min(h - side, cy - side / 2)),
                          width: min(w, side), height: min(h, side)).integral
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return try classify(image, crop: crop, channels: [3])[0]
    }

    /// Use the person's whole silhouette as context, on demand, so hands and
    /// longer hair aren't cut off at the edge of a face crop. Hair is class 1,
    /// exposed body skin class 2. Keep other people out with a separate matte.
    func person(_ image: CGImage, bounds: MaskRect) throws -> (hair: Prediction, skin: Prediction) {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let box = CGRect(x: bounds.x * w, y: bounds.y * h, width: bounds.width * w, height: bounds.height * h)
        let margin = 0.07 * max(box.width, box.height)
        let area = box.insetBy(dx: -margin, dy: -margin).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        let parts = try classify(image, crop: area, channels: [1, 2])
        return (parts[0], parts[1])
    }

    private func classify(_ image: CGImage, crop: CGRect, channels: [Int]) throws -> [Prediction] {
        var trace = SubjectFinder.Trace()
        let n = Self.side
        guard let part = image.cropping(to: crop), let rgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw Failure.image }
        context.interpolationQuality = .high
        context.draw(part, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure.image }
        let input = try MLMultiArray(shape: [1, 256, 256, 3], dataType: .float32)
        guard input.strides.map(\.intValue) == [n * n * 3, n * 3, 3, 1] else { throw Failure.layout }
        let dest = input.dataPointer.assumingMemoryBound(to: Float.self)
        for p in 0..<(n * n) {
            for c in 0..<3 { dest[p * 3 + c] = Float(bytes[4 * p + c]) / 127.5 - 1 }
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["rgb": MLFeatureValue(multiArray: input)])
        trace.mark("prepare-rgb")
        let output = try model.prediction(from: features)
        trace.mark("coreml")
        defer { trace.mark("channels") }
        guard let scores = output.featureValue(for: "scores")?.multiArrayValue, scores.dataType == .float32,
              scores.shape.map(\.intValue) == [1, n, n, 6] else { throw Failure.layout }
        let strides = scores.strides.map(\.intValue)
        let data = scores.dataPointer.assumingMemoryBound(to: Float.self)
        // The sign of the logit margin is the winning class. A narrow
        // transition leaves a soft edge at an uncertain boundary.
        return try channels.map { channel in
            let others = (0..<6).filter { $0 != channel }
            var alpha = [Float](repeating: 0, count: n * n)
            for y in 0..<n {
                for x in 0..<n {
                    let off = y * strides[1] + x * strides[2], stride = strides[3]
                    var other = -Float.infinity
                    for c in others { other = max(other, data[off + c * stride]) }
                    let margin = data[off + channel * stride] - other
                    guard margin.isFinite else { throw Failure.scores }
                    let t = max(0, min(1, margin * 0.4 + 0.5))
                    alpha[y * n + x] = t * t * (3 - 2 * t)
                }
            }
            return Prediction(crop: crop, alpha: alpha)
        }
    }
}
