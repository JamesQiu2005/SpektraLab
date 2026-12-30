//  SubjectFinder.swift — 主体, 背景 and 人: the subject and the people of a photograph, found on this Mac (PRD-E §5.3,
//  RFC-052 §5, §8.3, §9; M1c).
//
//  **What is asked** (RFC-052 §9), the on-device Vision passes. The trial adds a local
//  portrait matte after Vision's landmarks. Neither path downloads or uploads:
//
//  | mask | request | what comes back here (measured, `tools/subject_find.sh`) |
//  |---|---|---|
//  | 主体 (背景 by the part's invert) | `GenerateForegroundInstanceMaskRequest`, all instances, `generateScaledMask(for:scaledToImageFrom:)` | a float mask at the rendition's size, from a 512 × 512 model mask |
//  | 人 n | `GeneratePersonInstanceMaskRequest`, one instance at a time, scaled the same way | one mask a person, at the rendition's size |
//  | 全部人物 | `VNGeneratePersonSegmentationRequest` (the Objective-C one: `VisionDetector.people` says why), `.accurate`, 8-bit output | the model's size, whatever the input's: stretched over S |
//
//  Each request's revision is **pinned** (`.revision1`, the only one this system lists, and recorded in the asset's
//  provenance), never "the latest": a later system's revision 2 is a new detector, asked for by name in a later
//  build, never taken silently. All three Swift requests are declared for Mac Catalyst 18 in this SDK (Xcode 27.2's
//  `arm64e-apple-ios-macabi.swiftinterface`: `@available(… iOS 18.0 …)`), the app's floor; the segmentation is asked
//  through its `VN…` form all the same, for its pixels (`VisionDetector.people`).
//
//  **What it is found on**: a display-referred rendition of the *source* in S (RFC-052 §5) — the uncut decode after
//  EXIF orientation and, where the edit has it on, the decoder's lens correction: for a RAW the page's kept decode
//  (`RawProxy`) where it is large enough, else the RAW decoded by the app's own recipe (`RawExposure.prepare`, the
//  edit's decode settings); for any other file ImageIO's picture with its orientation applied. Never the developed
//  picture (the film, the paper and black and white must not change what a subject is), never a cut. Rendered once to
//  8-bit sRGB (the linear decode with sRGB's curve, clipped) at `renditionLongEdge`: see its note for the measurement.
//
//  **What it returns**: an 8-bit picture in S at the size the detector returned, capped at L_c (4096), and its
//  provenance (`FoundMask`: kind, instance, detector, revision, system build, the rendition's fingerprint, the decode
//  geometry). A result is tagged with the frame and the decode geometry it was made from (`FindTag`); a result that
//  lands after the page moved to another frame, or after the decode's geometry changed, is dropped (`focus`,
//  `Failure.dropped`). The page keeps one memo, the focused frame's (`people` a second time answers at once).
//
//  **When a request is not there** (an Intel Mac whose GPU the model does not run on, RFC-052 §9's gate 11, unverified
//  here): `Failure.unavailable`, which the interface says as "not available on this Mac"; the brush and the gradients
//  need no detector. `UnavailableDetector` forces that path for a check.
//
//  An actor of its own, off the main actor: a find is a decode and a model's run, 0.1–0.5 s warm, 1–3 s the first time
//  a launch asks (the model's load).

import CoreGraphics
import CoreImage
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import Vision

/// What a find is made from: the frame, its original and the decode the edit asks of it.
struct FindSource: Sendable, Equatable {
    var frame: UUID
    var url: URL
    var isRAW: Bool
    var decode: DecodeSettings
    /// A RAW’s uncut decode. Subject and People each check the required resolution before use.
    var proxy: URL? = nil
    /// The RAW decoder the source is decoded by (Settings', taken when the source was made, as a develop's request takes
    /// it: `EngineHost.Request.decoder`). Part of the tag: after Apple → LibRaw the canonical decode kept for 修复's finding
    /// is not the other decoder's, whose frame can be a pixel or two another size (`LibRawDecode`).
    var decoder: RawDecoderChoice = .current

    /// The decode's geometry as a word: what moves the picture in S. Today a RAW's lens correction, and whose it is
    /// with which distortion where the app corrects it (`LensCorrection.geometryWord`: "" otherwise, so other frames'
    /// words are what they were; the light falloff moves no pixel's place); orientation is the file's own and always
    /// applied.
    var geometry: String { isRAW ? "raw|lens=\(decode.lensCorrection ? 1 : 0)" + lensWord : "image" }
    var lensWord: String { LensCorrection.geometryWord(source: url, decode: decode, isRAW: isRAW) }
    var tag: FindTag { FindTag(frame: frame, geometry: geometry, decoder: isRAW ? decoder : .system) }
    /// The proxy at `url`, where it is the decoder's own (`RawExposure.madeBy`).
    func kept(_ url: URL?) -> (header: RawProxy.Header, pixels: Data)? {
        guard let url, let kept = RawProxy.read(url), RawExposure.madeBy(decoder, how: kept.header.how) else { return nil }
        return kept
    }
    /// The RAW by the app's own recipe and the source's decoder; LibRaw's failure is a source that cannot be read, in its
    /// words (`LibRawFailure.record`, through `noSource`), never Apple's decode in its place.
    func prepared<E: Error>(longEdge: Int, noSource: (String) -> E) throws -> RawExposure.Prepared? {
        do { return try RawExposure.prepared(url, settings: decode, longEdge: longEdge, decoder: decoder) }
        catch let refusal as LibRawDecode.Refusal { throw noSource(refusal.description) }
    }
    /// The layer's `madeOn` for a mask found on this source (RFC-052 §8.1).
    var madeOn: MaskMadeOn { MaskMadeOn(lensCorrection: isRAW && decode.lensCorrection, lensWord: lensWord) }
}

/// Which frame and which decode a result is of. `geometry` is the provenance a found mask keeps (`FoundMask.decodeGeometry`);
/// `decoder` is not kept with it, and drops a result or a memo of the other decoder's decode.
struct FindTag: Hashable, Sendable {
    var frame: UUID
    var geometry: String
    var decoder: RawDecoderChoice = .system
}

/// One found mask, not yet kept: its picture and provenance, and the box of its covered part.
struct FoundResult: Sendable {
    var tag: FindTag
    /// The provenance (`invert` false: 背景 is the part's).
    var mask: FoundMask
    var picture: FoundPicture
    /// The box of what is covered (≥ ½), in S; nil where nothing is.
    var box: MaskRect?
}

/// 人's menu (MASKS-SPEC §6.4): 全部人物 and each person, with the square the menu shows of them.
struct PeopleResult: Sendable {
    struct Person: Sendable {
        /// 1-based, the menu's 人物 n.
        var number: Int
        var found: FoundResult
        /// A square of the photograph (in its pixels) round the person, in S: the menu's 28 × 28.
        var thumbnail: MaskRect
        var features: PortraitFeatures?
        var hasDetails: Bool { features != nil }
    }
    var tag: FindTag
    /// 全部人物 (`GeneratePersonSegmentationRequest`); nil where nobody is found.
    var all: FoundResult?
    var people: [Person]
    /// Faces have their own left-to-right numbering. A back view may have no face,
    /// and two faces in a group may share a single Vision person instance.
    var faces: [Person] = []
    var faceDetectionFailed = false
    /// The count 全部人物 shows: the people the instance request found.
    var count: Int { people.count }

    /// One entry per visible person. The detector indices stay separate and
    /// are never used as evidence that a face belongs to a particular body.
    struct Portrait: Identifiable, Equatable, Sendable {
        var number: Int
        var person: Int?
        var face: Int?
        var allowsBody: Bool
        var id: Int { person ?? -(face ?? 0) }
        var thumbnailKey: Int { face.map { -$0 } ?? id }
    }
    private(set) var portraits: [Portrait] = []

    /// Resolve once on the finder actor. Count only supported face pixels and
    /// skip the blank area around them. Never attach arms shared by two faces.
    mutating func resolvePortraits() {
        let scores = faces.map { face in
            people.map { person in
                SubjectFinder.overlap(face.found.picture, under: person.found.picture, within: face.found.box)
            }
        }
        var paired = Set<Int>()
        var cards: [Portrait] = []
        for (i, p) in people.enumerated() {
            let matches = faces.indices.filter { scores[$0][i] >= 0.35 }
            let f = matches.first
            let unique = matches.count == 1 && f.map { j in
                let other = people.indices.filter { $0 != i }.map { scores[j][$0] }.max() ?? 0
                return scores[j][i] >= 0.60 && scores[j][i] - other >= 0.20
            } == true
            // A merged instance already has an All People row. Listing it
            // again would invent an extra individual in this group.
            if matches.count > 1 && people.count == 1 { continue }
            let face = unique ? f.map { faces[$0] } : nil
            if let face { paired.insert(face.number) }
            let separate = !faceDetectionFailed && !scores.contains { $0[i] >= 0.16 }
            cards.append(Portrait(number: p.number, person: p.number, face: face?.number,
                                  allowsBody: face?.hasDetails ?? separate))
        }
        for f in faces where !paired.contains(f.number) {
            cards.append(Portrait(number: cards.count + 1, person: nil, face: f.number, allowsBody: false))
        }
        // Give the visible menu its own stable left-to-right numbering.
        // Vision's first instance may be the person in the middle. Use the
        // face centre when available, otherwise the person's silhouette.
        func centre(_ card: Portrait) -> Double {
            let box = faces.first { $0.number == card.face }?.found.box
                ?? people.first { $0.number == card.person }?.found.box
            return (box?.x ?? 0) + (box?.width ?? 0) * 0.5
        }
        cards.sort { centre($0) < centre($1) }
        for i in cards.indices { cards[i].number = i + 1 }
        portraits = cards
    }
}

/// What finds the masks: Vision, or a check's stand-in.
protocol MaskDetector: Sendable {
    /// Every instance of the foreground as one mask; nil where nothing is found.
    func subject(_ image: CGImage) async throws -> FoundPicture?
    /// One mask a person.
    func persons(_ image: CGImage) async throws -> [FoundPicture]
    /// All people as one matte, at the model's size; nil where nobody is.
    func people(_ image: CGImage) async throws -> FoundPicture?
    /// Jaw contours in the rendition's pixel coordinates, top row first.
    func faceContours(_ image: CGImage) async throws -> [PortraitFeatures]
}

extension MaskDetector {
    func faceContours(_ image: CGImage) async throws -> [PortraitFeatures] { [] }
}

actor SubjectFinder {
    /// Opt-in stage times, independent of the check driver's menu settling delay.
    /// Only the stage and elapsed time leave this scope, never pixels or file names.
    struct Trace {
        #if DEBUG
        static let enabled = ProcessInfo.processInfo.environment["SPK_PORTRAIT_TRACE"] == "1"
        private var previous = DispatchTime.now().uptimeNanoseconds
        #endif
        mutating func mark(_ stage: StaticString) {
            #if DEBUG
            guard Self.enabled else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            print("portrait-trace \(stage) \(Double(now - previous) / 1_000_000) ms")
            previous = now
            #endif
        }
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The request does not run on this Mac (its model, its GPU): the button says "not available on this Mac".
        case unavailable(String)
        /// The source could not be read or decoded.
        case noSource(String)
        /// The request ran and failed.
        case failed(String)
        /// The page moved to another frame, or the decode's geometry changed, while it was looked for.
        case dropped
        var description: String {
            switch self {
            case .unavailable(let s): "not available on this Mac: \(s)"
            case .noSource(let s): "the photograph could not be read for finding: \(s)"
            case .failed(let s): "finding failed: \(s)"
            case .dropped: "a result for a frame or decode that is no longer open: dropped"
            }
        }
    }

    /// The detectors' names and pinned revisions, as the provenance records them.
    static let subjectDetector = "GenerateForegroundInstanceMaskRequest"
    static let personDetector = "GeneratePersonInstanceMaskRequest"
    static let peopleDetector = "GeneratePersonSegmentationRequest.accurate"
    static let revision = 1
    /// L_c (RFC-052 §4.4): a found picture is never larger.
    static let maxLongEdge = 4096
    /// **The rendition's long edge: 2048.** The two instance requests answer at the rendition's size, upscaled from a
    /// 512 × 512 model mask, so this is the found picture's size too. Measured (`tools/subject_find.sh --sizes`, this
    /// Mac, an M3 Max, 2026-11-13; five photographs, 24–60 MP RAWs and a JPEG; a process an edge): against 4096's mask,
    /// 2048's mean difference is 0.0002–0.0013 of full scale for 主体 (IoU at ½ 0.996–0.999) and 0.0007–0.0019 for a
    /// person (IoU 0.98–0.995, where the two runs number the same person alike); 1024's is 2–4 times that (a person's
    /// IoU 0.83–0.97). The cost hardly moves with it: the request 0.03–0.06 s warm (主体) and 0.13–0.53 s (人) from 1024
    /// to 4096, and the peak footprint is the RAW's decode (0.5–1.2 GB at any edge), not the mask's. 2048 is where the
    /// difference stops falling; 4096 would double the file and the bake's read for nothing the model saw.
    static let renditionLongEdge = 2048

    let detector: any MaskDetector
    let files: FoundMaskFiles
    let renditionLongEdge: Int
    private var focused: FindTag?
    private struct Memo {
        var tag: FindTag
        var subject: FoundResult?
        var people: PeopleResult?
        // Reuse the bounded sRGB rendition on demand. Never re-decode a RAW to expand a menu.
        var portraitSource: CGImage?
    }
    private var memo: Memo?
    private var context: CIContext?
    private let faceModelURL: URL?
    private var faceModel: FaceMatteModel?

    init(detector: any MaskDetector = VisionDetector(), files: FoundMaskFiles = .shared,
         renditionLongEdge: Int = SubjectFinder.renditionLongEdge,
         faceModelURL: URL? = FaceSelection.trialModel) {
        self.faceModelURL = faceModelURL
        self.detector = detector; self.files = files; self.renditionLongEdge = renditionLongEdge
    }

    /// The frame and decode the page shows now; nil when no page is open (a driver's run: every result is taken).
    /// A result whose tag is not this when it lands is dropped, and the memo of another tag goes.
    func focus(_ tag: FindTag?) {
        focused = tag
        if let memo, memo.tag != tag { self.memo = nil }
    }

    // MARK: finding

    /// 主体 (and 背景, the same result with the part's invert): every foreground instance as one mask. `again` is
    /// 重新查找: the detector asked again, whatever the memo holds. Nil where nothing is found.
    func subject(_ source: FindSource, again: Bool = false) async throws -> FoundResult? {
        let tag = source.tag
        if !again, let memo, memo.tag == tag, let kept = memo.subject { return kept }
        let (image, fingerprint) = try rendition(source)
        let found: FoundPicture?
        do { found = try await detector.subject(image) } catch { throw Self.failure(error) }
        try landed(tag)
        guard let found else { return nil }
        let result = Self.result(found, what: .subject, instance: 0, detector: Self.subjectDetector, tag: tag, fingerprint: fingerprint)
        remember(tag) { $0.subject = result }
        return result
    }

    /// 人: each person and 全部人物, with the menu's squares. `again` as for `subject`.
    func people(_ source: FindSource, again: Bool = false) async throws -> PeopleResult {
        let tag = source.tag
        if !again, let memo, memo.tag == tag, let kept = memo.people { return kept }
        var trace = Trace()
        let (image, fingerprint) = try rendition(source, forPeople: true)
        trace.mark("rendition")
        let persons: [FoundPicture], all: FoundPicture?
        do {
            persons = try await detector.persons(image)
            trace.mark("vision-instances")
            all = try await detector.people(image)
            trace.mark("vision-all")
        } catch { throw Self.failure(error) }
        try landed(tag)
        let size = PixelSize(width: image.width, height: image.height)
        var allResult = all.map { Self.result($0, what: .people, instance: 0, detector: Self.peopleDetector, tag: tag, fingerprint: fingerprint) }
        var people: [PeopleResult.Person] = []
        for (i, p) in persons.enumerated() {
            let r = Self.result(p, what: .person, instance: i + 1, detector: Self.personDetector, tag: tag, fingerprint: fingerprint)
            guard let box = r.box else { continue }
            // A phantom: an instance 全部人物 does not lie over is not a person (`overlap`'s note).
            guard let a = allResult, a.box != nil, Self.overlap(r.picture, under: a.picture, within: box) >= Self.personOverlap else { continue }
            people.append(PeopleResult.Person(number: people.count + 1, found: r, thumbnail: Self.square(box, in: size)))
        }
        if allResult?.box == nil && people.isEmpty { allResult = nil }
        var result = PeopleResult(tag: tag, all: allResult, people: people)
        let matte = allResult?.picture
        trace.mark("filter-instances")
        if matte != nil || faceModelURL != nil {
            do {
                let jaws = try await detector.faceContours(image)
                trace.mark("vision-contours")
                try landed(tag)
                // Even a group photo should not add one 2048² allocation per
                // face. Keep the additional menu planes within ~16 MiB.
                let scale = min(1.0, sqrt(16_777_216 / (Double(image.width * image.height) * Double(max(1, jaws.count)))))
                let ordered = jaws.filter { $0.jaw.count >= 5 && $0.jaw.allSatisfy { $0.x.isFinite && $0.y.isFinite } }
                    .sorted { a, b in
                        let p = a.jaw[a.jaw.count / 2], q = b.jaw[b.jaw.count / 2]
                        return p.x == q.x ? p.y < q.y : p.x < q.x
                    }
                if let url = faceModelURL, faceModel == nil, !ordered.isEmpty {
                    faceModel = try FaceMatteModel(url: url)
                    trace.mark("model-open")
                }
                for features in ordered {
                    try Task.checkCancellation()
                    defer { trace.mark("face-plane") }
                    let jaw = features.jaw
                    guard let start = jaw.first, let end = jaw.last else { continue }
                    let width = hypot(end.x - start.x, end.y - start.y)
                    guard PortraitConfidence.evaluate(landmarks: features.confidence, faceWidth: width,
                                                      overlap: 1, resolved: false) != .reject else { continue }
                    // Release temporary Core ML buffers between people, even in a very large group.
                    let prediction = try autoreleasepool { try faceModel?.predict(image, jaw: jaw) }
                    trace.mark("prediction")
                    guard let (plane, support) = Self.facePicture(jaw, in: size, under: matte, scale: scale, prediction: prediction) else { continue }
                    let human = matte.map { Self.overlap(plane, under: $0) } ?? 0
                    // A body model alone can miss a face in the back row. In
                    // that case require landmarks at both scales and the
                    // independent face class on the local crop.
                    guard human >= 0.16 || (prediction != nil && features.corroborated &&
                                           features.confidence >= 0.80 && support >= 0.60) else { continue }
                    let quality = PortraitConfidence.evaluate(landmarks: features.confidence, faceWidth: width * scale,
                                                               overlap: support, resolved: prediction != nil && features.resolved)
                    guard quality != .reject else { continue }
                    let number = result.faces.count + 1
                    let detector = prediction == nil ? FoundMask.faceDetector : FoundMask.segmentedFaceDetector
                    var face = Self.result(plane, what: .person, instance: number, detector: detector,
                                           tag: tag, fingerprint: fingerprint)
                    face.mask.revision = VNDetectFaceLandmarksRequestRevision3
                    guard let box = face.box, FaceSelection.match(box, in: result.faces) == nil else { continue }
                    result.faces.append(.init(number: number, found: face, thumbnail: Self.square(box, in: size),
                                              features: quality == .regions ? features : nil))
                }
            } catch {
                try landed(tag)
                if Task.isCancelled { throw Failure.dropped }
                result.faceDetectionFailed = true
            }
        }
        result.resolvePortraits()
        trace.mark("associate")
        let needsPortrait = result.faces.contains(where: \.hasDetails) ||
            (faceModelURL != nil && result.portraits.contains { $0.allowsBody })
        remember(tag) {
            $0.people = result
            $0.portraitSource = needsPortrait ? image : nil
        }
        return result
    }

    /// Apple supplies the contour from cheek to cheek through the chin, not a
    /// forehead. Close in the face's rotated frame. With the model this is
    /// just an outer bound on the semantic plane. Otherwise keep the arc
    /// conservative and intersect with the person's whole-body matte.
    static func facePicture(_ jaw: [CGPoint], in size: PixelSize, under matte: FoundPicture?,
                            scale: Double, prediction: FaceMatteModel.Prediction? = nil) -> (FoundPicture, Double)? {
        guard jaw.count >= 5, jaw.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let a = jaw.first, let b = jaw.last else { return nil }
        let dx = b.x - a.x, dy = b.y - a.y, width = hypot(dx, dy)
        guard width >= 6, width <= hypot(Double(size.width), Double(size.height)) else { return nil }
        let chin = jaw[jaw.count / 2]
        let depth = ((chin.y - a.y) * dx - (chin.x - a.x) * dy) / width
        guard abs(depth) > width * 0.16 else { return nil }
        let upper = prediction == nil ? min(width * 0.52, max(width * 0.28, abs(depth) * 0.54)) : width * 0.93
        let lift = upper * (depth < 0 ? -1 : 1)
        let ux = dy / width * lift, uy = -dx / width * lift
        let path = CGMutablePath()
        path.addLines(between: jaw)
        path.addCurve(to: a, control1: CGPoint(x: b.x + ux, y: b.y + uy),
                      control2: CGPoint(x: a.x + ux, y: a.y + uy))
        path.closeSubpath()
        let w = max(1, Int((Double(size.width) * scale).rounded()))
        let h = max(1, Int((Double(size.height) * scale).rounded()))
        let sx = Double(w) / Double(size.width), sy = Double(h) / Double(size.height)
        let radius = max(1, Int((width * sx * 0.012).rounded()))
        let bounds = path.boundingBoxOfPath.applying(CGAffineTransform(scaleX: sx, y: sy))
            .insetBy(dx: -CGFloat(radius), dy: -CGFloat(radius)).integral
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard !bounds.isEmpty else { return nil }

        // The scratch buffers only cover the contour and its feather.
        // A small face does not need a frame-sized blur.
        let bw = Int(bounds.width), bh = Int(bounds.height)
        var local = [UInt8](repeating: 0, count: bw * bh)
        let drawn = local.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: bw, height: bh, bitsPerComponent: 8,
                                      bytesPerRow: bw, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            // Bitmap contexts draw from the lower left. The stored first
            // row and all the landmarks use the upper left of this crop.
            ctx.translateBy(x: 0, y: CGFloat(bh))
            ctx.scaleBy(x: 1, y: -1)
            ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
            ctx.scaleBy(x: sx, y: sy)
            ctx.addPath(path)
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fillPath()
            return true
        }
        guard drawn else { return nil }
        // Feather over about one percent of the face width, not of the frame.
        // Sliding sums keep the work independent of the radius.
        func softened(_ src: [UInt8], lines: Int, length: Int, step: Int, stride: Int) -> [UInt8] {
            var dst = [UInt8](repeating: 0, count: src.count)
            for line in 0..<lines {
                let base = line * stride
                var sum = 0
                for k in -radius...radius { sum += Int(src[base + min(length - 1, max(k, 0)) * step]) }
                for i in 0..<length {
                    dst[base + i * step] = UInt8((sum + radius) / (radius * 2 + 1))
                    sum -= Int(src[base + max(0, i - radius) * step])
                    sum += Int(src[base + min(length - 1, i + radius + 1) * step])
                }
            }
            return dst
        }
        local = softened(local, lines: bh, length: bw, step: 1, stride: bw)
        local = softened(local, lines: bw, length: bh, step: bw, stride: 1)
        let x0 = Int(bounds.minX), y0 = Int(bounds.minY)
        var bytes = [UInt8](repeating: 0, count: w * h)
        var covered = 0, inside = 0
        for y in 0..<bh {
            for x in 0..<bw {
                let value = Int(local[y * bw + x])
                if value == 0 { continue }
                let m: Int
                if let prediction {
                    let confidence = prediction.value(x: (CGFloat(x + x0) + 0.5) / sx, y: (CGFloat(y + y0) + 0.5) / sy)
                    m = Int((confidence * 255).rounded())
                } else if let matte {
                    let mx = min(matte.width - 1, (2 * (x + x0) + 1) * matte.width / (2 * w))
                    let my = min(matte.height - 1, (2 * (y + y0) + 1) * matte.height / (2 * h))
                    m = Int(matte.bytes[my * matte.width + mx])
                } else { return nil }
                if value >= 128 { covered += 1; if m >= 128 { inside += 1 } }
                bytes[(y0 + y) * w + x0 + x] = UInt8((value * m + 127) / 255)
            }
        }
        guard covered > 0, inside >= 24, inside * 100 >= covered * (prediction == nil ? 50 : 36) else { return nil }
        return (FoundPicture(width: w, height: h, bytes: bytes), Double(inside) / Double(covered))
    }

    /// Expand just the chosen face. A stale caller cannot use a newer
    /// frame's face with the same menu number.
    func portraitRegions(_ number: Int, source: FindSource) throws -> PortraitRegions.Options {
        try landed(source.tag)
        guard let memo, memo.tag == source.tag, let group = memo.people,
              let face = group.faces.first(where: { $0.number == number }) else { throw Failure.dropped }
        guard face.hasDetails, let image = memo.portraitSource, let faceModel else { return [.wholeFace: face.found] }
        return try PortraitRegions.make(face, in: group, image: image, model: faceModel)
    }

    /// A body-only selection uses the person plane as its own anchor. No
    /// facial landmark or visit to a face submenu is necessary.
    func bodyRegions(_ number: Int, source: FindSource) throws -> PortraitRegions.Options {
        try landed(source.tag)
        guard let memo, memo.tag == source.tag, let group = memo.people,
              let card = group.portraits.first(where: { $0.person == number }),
              card.allowsBody, let image = memo.portraitSource,
              let person = group.people.first(where: { $0.number == number }) else { return [:] }
        if faceModel == nil, let url = faceModelURL { faceModel = try FaceMatteModel(url: url) }
        guard let faceModel else { return [:] }
        return try PortraitRegions.body(person.found, image: image, model: faceModel)
    }

    /// Precompute the preview keys here. The main actor only switches
    /// references on hover. No file is written until the user applies.
    func preparePortrait(_ card: PeopleResult.Portrait, source: FindSource) throws
        -> (PortraitRegions.Options, [PortraitRegion: MaskPart]) {
        guard memo?.tag == source.tag, memo?.people?.portraits.contains(card) == true else { throw Failure.dropped }
        var trace = Trace()
        let options: PortraitRegions.Options
        if let number = card.face { options = try portraitRegions(number, source: source) }
        else if let number = card.person { options = try bodyRegions(number, source: source) }
        else { throw Failure.dropped }
        var parts: [PortraitRegion: MaskPart] = [:]
        trace.mark("region-masks")
        for (key, choice) in options {
            try Task.checkCancellation()
            var part = MaskPart.found(choice.mask, asset: FoundMaskFiles.asset(choice.picture, choice.mask))
            part.faceBounds = choice.box
            parts[key] = part
        }
        trace.mark("region-keys")
        return (options, parts)
    }

    func keepPortrait(_ groups: [Set<PortraitRegion>], from options: PortraitRegions.Options,
                      join: MaskPart.Join) async throws -> [MaskPart] {
        var parts: [MaskPart] = []
        for group in groups {
            guard let selection = PortraitRegions.combined(group, from: options) else { throw Failure.dropped }
            try landed(selection.tag)
            parts.append(try await part(selection, join: join))
            try landed(selection.tag)
        }
        return parts
    }

    // MARK: keeping

    /// A found result kept as the frame's file (`FoundMaskFiles.write`), and the part that names it: 背景 is the same
    /// file with the part's invert. Throws `FoundMaskFiles.Failure` where it cannot be written.
    func part(_ found: FoundResult, background: Bool = false, join: MaskPart.Join = .add) async throws -> MaskPart {
        let asset = try await files.write(found.picture, found.mask, frame: found.tag.frame)
        var mask = found.mask
        mask.invert = background
        var part = MaskPart.found(mask, asset: asset, join: join)
        if mask.isFace || mask.isPersonArea { part.faceBounds = found.box }
        return part
    }

    // MARK: the tag

    private func landed(_ tag: FindTag) throws {
        if let focused, focused != tag { throw Failure.dropped }
    }

    private func remember(_ tag: FindTag, _ change: (inout Memo) -> Void) {
        var m = memo?.tag == tag ? memo! : Memo(tag: tag)
        change(&m)
        memo = m
    }

    static func failure(_ error: Error) -> Failure {
        if let f = error as? Failure { return f }
        if #available(iOS 18.0, macOS 15.0, macCatalyst 18.0, *), let v = error as? VisionError {
            switch v {
            case .unsupportedComputeDevice(let s), .unsupportedComputeStage(let s), .unsupportedRequest(let s),
                 .unsupportedRevision(let s), .invalidModel(let s): return .unavailable(s)
            default: return .failed("\(v)")
            }
        }
        let ns = error as NSError
        if ns.domain == VNErrorDomain, [VNErrorCode.unsupportedRevision.rawValue, VNErrorCode.unsupportedRequest.rawValue,
                                         VNErrorCode.unsupportedComputeStage.rawValue, VNErrorCode.unsupportedComputeDevice.rawValue,
                                         VNErrorCode.notImplemented.rawValue].contains(ns.code) {
            return .unavailable(ns.localizedDescription)
        }
        return .failed("\(error)")
    }

    // MARK: the result

    /// A detector's picture as a result: capped at L_c, its provenance, its box.
    static func result(_ picture: FoundPicture, what: FoundMask.What, instance: Int, detector: String, tag: FindTag,
                       fingerprint: String) -> FoundResult {
        let pic = capped(picture)
        let mask = FoundMask(what: what, instance: instance, invert: false, width: pic.width, height: pic.height,
                             detector: detector, revision: revision, system: system, fingerprint: fingerprint,
                             decodeGeometry: tag.geometry)
        return FoundResult(tag: tag, mask: mask, picture: pic, box: box(pic))
    }

    /// The system the detector ran on: "Version 27.0.1 (Build 26A434)".
    static var system: String { ProcessInfo.processInfo.operatingSystemVersionString }

    /// A picture no larger than L_c on its long edge: averaged down by whole areas where it is larger (never seen
    /// from these requests at a rendition of 4096 or less; said, not assumed).
    static func capped(_ p: FoundPicture, maxLongEdge: Int = SubjectFinder.maxLongEdge) -> FoundPicture {
        let long = max(p.width, p.height)
        guard long > maxLongEdge else { return p }
        let k = Double(maxLongEdge) / Double(long)
        let w = max(1, Int((Double(p.width) * k).rounded())), h = max(1, Int((Double(p.height) * k).rounded()))
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let y0 = y * p.height / h, y1 = max(y0 + 1, (y + 1) * p.height / h)
            for x in 0..<w {
                let x0 = x * p.width / w, x1 = max(x0 + 1, (x + 1) * p.width / w)
                var sum = 0
                for yy in y0..<y1 { for xx in x0..<x1 { sum += Int(p.bytes[yy * p.width + xx]) } }
                out[y * w + x] = UInt8((Double(sum) / Double((y1 - y0) * (x1 - x0))).rounded())
            }
        }
        return FoundPicture(width: w, height: h, bytes: out)
    }

    /// Eight mask texels at once, still the exact >= 128 cutoff. A scan
    /// starts on an arbitrary column and must never step across a row.
    private static let coveredBits: UInt64 = 0x8080808080808080

    /// The box of the texels at ½ or more, in S; nil where there are none.
    static func box(_ p: FoundPicture) -> MaskRect? {
        var x0 = p.width, y0 = p.height, x1 = -1, y1 = -1
        p.bytes.withUnsafeBytes { bytes in
            for y in 0..<p.height {
                let row = y * p.width
                var x = 0
                var left = p.width, right = -1
                while x + 8 <= p.width {
                    let bits = bytes.loadUnaligned(fromByteOffset: row + x, as: UInt64.self).littleEndian & coveredBits
                    if bits != 0 {
                        if left == p.width { left = x + bits.trailingZeroBitCount / 8 }
                        right = x + 7 - bits.leadingZeroBitCount / 8
                    }
                    x += 8
                }
                while x < p.width {
                    if bytes[row + x] >= 128 {
                        left = min(left, x)
                        right = x
                    }
                    x += 1
                }
                if right >= 0 {
                    x0 = min(x0, left); x1 = max(x1, right); y0 = min(y0, y); y1 = y
                }
            }
        }
        guard x1 >= 0 else { return nil }
        let w = Double(p.width), h = Double(p.height)
        return MaskRect(x: Double(x0) / w, y: Double(y0) / h, width: Double(x1 - x0 + 1) / w, height: Double(y1 - y0 + 1) / h)
    }

    /// **The phantom person** (M1c step 0d): on a street with nobody in it (`SampleSources/scene_raw_srgb.jpg`) the
    /// per-person request answered one soft "person" over the cars while 全部人物 — the segmentation, another model —
    /// was empty. So an instance is a person only where 全部人物 lies over it: **the share of the instance's covered
    /// texels (≥ ½) at which 全部人物, sampled at the same place in S, is ≥ ½, at least `personOverlap`**. 全部人物
    /// empty: nobody. Measured (`found_mask_selftest --shares`, section K, this Mac 2026-11-13, `plain_bund.jpg` and
    /// `tools/subject_find.sh`'s eight photographs): the 16 people's shares are 0.658–1.000 (a person half behind
    /// another is the low one); the two phantoms' are 0.000 — the street's cars, and on `032_GFX100RF…DSCF1220.RAF` a
    /// flock of pigeons (looked at: `build/masks-check/found/…/person-1-over.png`). 0.25 is far from both.
    static let personOverlap = 0.25

    /// The share of `instance`'s texels at ½ or more under which `all` (any size, stretched over S) is ½ or more; 0
    /// where the instance covers nothing.
    static func overlap(_ instance: FoundPicture, under all: FoundPicture, within box: MaskRect? = nil) -> Double {
        var covered = 0, under = 0
        let x0 = max(0, Int((box?.x ?? 0) * Double(instance.width)) - 1)
        let y0 = max(0, Int((box?.y ?? 0) * Double(instance.height)) - 1)
        let x1 = min(instance.width, Int(((box?.x ?? 0) + (box?.width ?? 1)) * Double(instance.width)) + 1)
        let y1 = min(instance.height, Int(((box?.y ?? 0) + (box?.height ?? 1)) * Double(instance.height)) + 1)
        guard x0 < x1, y0 < y1 else { return 0 }
        // Precompute the centre-sample lookup once per column. For equal
        // grids use a bit intersection, not another resampling of the mask.
        let equalWidth = instance.width == all.width
        let columns = equalWidth ? [] : (x0..<x1).map { x in
            min(all.width - 1, Int((Double(x) + 0.5) / Double(instance.width) * Double(all.width)))
        }
        instance.bytes.withUnsafeBytes { a in
            all.bytes.withUnsafeBytes { b in
                for y in y0..<y1 {
                    let row = y * instance.width
                    let ay = min(all.height - 1, Int((Double(y) + 0.5) / Double(instance.height) * Double(all.height)))
                    let other = ay * all.width
                    var x = x0
                    while x + 8 <= x1 {
                        var bits = a.loadUnaligned(fromByteOffset: row + x, as: UInt64.self).littleEndian & coveredBits
                        covered += bits.nonzeroBitCount
                        if equalWidth {
                            let mask = b.loadUnaligned(fromByteOffset: other + x, as: UInt64.self).littleEndian
                            under += (bits & mask).nonzeroBitCount
                        } else {
                            while bits != 0 {
                                let column = columns[x - x0 + bits.trailingZeroBitCount / 8]
                                if b[other + column] >= 128 { under += 1 }
                                bits &= bits - 1
                            }
                        }
                        x += 8
                    }
                    while x < x1 {
                        if a[row + x] >= 128 {
                            covered += 1
                            if b[other + (equalWidth ? x : columns[x - x0])] >= 128 { under += 1 }
                        }
                        x += 1
                    }
                }
            }
        }
        return covered == 0 ? 0 : Double(under) / Double(covered)
    }

    /// A square of the photograph's pixels round `box` (10 % beyond its longer side), moved inside the picture and no
    /// larger than its shorter side: the menu's thumbnail of a person.
    static func square(_ box: MaskRect, in size: PixelSize) -> MaskRect {
        let W = Double(size.width), H = Double(size.height)
        let side = min(max(box.width * W, box.height * H) * 1.1, min(W, H))
        let cx = (box.x + box.width / 2) * W, cy = (box.y + box.height / 2) * H
        let x = min(max(cx - side / 2, 0), W - side), y = min(max(cy - side / 2, 0), H - side)
        return MaskRect(x: x / W, y: y / H, width: side / W, height: side / H)
    }

    // MARK: the rendition

    /// The source in S, display-referred, 8-bit sRGB, at `renditionLongEdge` at most; and its fingerprint (32 hex of
    /// SHA-256 over its RGBA bytes — what the detector was handed, exactly).
    func rendition(_ source: FindSource, forPeople: Bool = false) throws -> (CGImage, String) {
        let ctx = readied()
        defer { ctx.clearCaches() }
        let edge = renditionLongEdge
        var image: CIImage
        var sourcePixels: Double? = nil
        if source.isRAW {
            // A normal page already has an uncropped 1920 RAW decode.
            // Reopening a 45 MP original just for the last 128 pixels forces
            // a second RAW allocation. Only People accepts the page size.
            // Never accept a smaller thumbnail, another decoder or a canvas
            // with film, crop, local adjustments or an output LUT baked in.
            let minimum = forPeople && edge == Self.renditionLongEdge ? 1920 : edge
            if let kept = source.kept(source.proxy), max(kept.header.width, kept.header.height) >= minimum {
                #if DEBUG
                if Trace.enabled { print("portrait-input proxy \(kept.header.width)x\(kept.header.height)") }
                #endif
                image = RawExposure.scaled(RawProxy.image(kept.header, pixels: kept.pixels), toLongEdge: edge)
            } else {
                guard let prepared = try source.prepared(longEdge: edge, noSource: Failure.noSource) else {
                    throw Failure.noSource(source.url.lastPathComponent)
                }
                image = prepared.image
                sourcePixels = prepared.sourcePixels
            }
        } else {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceThumbnailMaxPixelSize: edge,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceShouldCacheImmediately: true]
            guard let s = CGImageSourceCreateWithURL(source.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let small = CGImageSourceCreateThumbnailAtIndex(s, 0, options as CFDictionary) else {
                throw Failure.noSource(source.url.lastPathComponent)
            }
            image = CIImage(cgImage: small)
        }
        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 0, h > 0 else { throw Failure.noSource("an empty picture") }
        image = image.transformed(by: .init(translationX: -extent.origin.x, y: -extent.origin.y))
        let rowBytes = w * 4
        var bytes = Data(count: rowBytes * h)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        // In bands, as `FrameDecoder` renders a RAW made smaller: 2 MP of the decode a band (its header's measure).
        let bands = min(h, max(1, Int(((sourcePixels ?? 0) / 2_000_000).rounded(.up)), Int((Double(w * h) / 4_000_000).rounded(.up))))
        bytes.withUnsafeMutableBytes { raw in
            for b in 0..<bands {
                autoreleasepool {
                    let r0 = h * b / bands, r1 = h * (b + 1) / bands
                    ctx.render(image, toBitmap: raw.baseAddress! + r0 * rowBytes, rowBytes: rowBytes,
                               bounds: CGRect(x: 0, y: h - r1, width: w, height: r1 - r0), format: .RGBA8, colorSpace: srgb)
                }
            }
        }
        var hash = SHA256()
        bytes.withUnsafeBytes { hash.update(bufferPointer: $0) }
        let fingerprint = hash.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: srgb,
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                               decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure.noSource("the rendition")
        }
        return (cg, fingerprint)
    }

    private func readied() -> CIContext {
        if let context { return context }
        let c = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                    .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false, .highQualityDownsample: true])
        context = c
        return c
    }
}

// MARK: - Vision

/// The three requests, revision 1 pinned (`SubjectFinder`'s header).
struct VisionDetector: MaskDetector {
    func subject(_ image: CGImage) async throws -> FoundPicture? {
        guard #available(iOS 18.0, macOS 15.0, macCatalyst 18.0, *) else { throw SubjectFinder.Failure.unavailable("this system") }
        let handler = ImageRequestHandler(image)
        guard let o = try await handler.perform(GenerateForegroundInstanceMaskRequest(.revision1)), !o.allInstances.isEmpty else { return nil }
        return try Self.picture(o.generateScaledMask(for: o.allInstances, scaledToImageFrom: handler))
    }

    func persons(_ image: CGImage) async throws -> [FoundPicture] {
        // A system without the per-person Swift API can still offer the
        // older Objective-C all-people and landmark requests independently.
        guard #available(iOS 18.0, macOS 15.0, macCatalyst 18.0, *) else { return [] }
        let handler = ImageRequestHandler(image)
        guard let o = try await handler.perform(GeneratePersonInstanceMaskRequest(.revision1)) else { return [] }
        var trace = SubjectFinder.Trace()
        return try o.allInstances.sorted().map { index in
            defer { trace.mark("vision-scale-and-pack") }
            return try autoreleasepool {
                try Self.picture(o.generateScaledMask(for: IndexSet(integer: index), scaledToImageFrom: handler))
            }
        }
    }

    func faceContours(_ image: CGImage) async throws -> [PortraitFeatures] {
        try FaceSelection.contours(image)
    }

    /// 全部人物 through the Objective-C request, `VNGeneratePersonSegmentationRequest` (the same model, revision 1
    /// pinned, `.accurate`): the Swift request's matte can be read as pixels only through `pixelBuffer` (macOS 27) or
    /// `cgImage`, which came back 32 bits a pixel here for an 8-bit request (measured 2026-11-13) — a conversion this
    /// would have to undo. The `VN…` observation hands the `CVPixelBuffer` itself, on every system the app runs on.
    func people(_ image: CGImage) async throws -> FoundPicture? {
        let request = VNGeneratePersonSegmentationRequest()
        request.revision = VNGeneratePersonSegmentationRequestRevision1
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        guard let o = request.results?.first else { return nil }
        return try Self.picture(o.pixelBuffer)
    }

    /// A one-component mask (8-bit or 32-bit float) as 8 bits, rows tight: v ↦ round(255 · clamp(v, 0, 1)).
    static func picture(_ b: CVPixelBuffer) throws -> FoundPicture {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), row = CVPixelBufferGetBytesPerRow(b)
        guard let base = CVPixelBufferGetBaseAddress(b) else { throw SubjectFinder.Failure.failed("an empty mask") }
        var out = [UInt8](repeating: 0, count: w * h)
        switch CVPixelBufferGetPixelFormatType(b) {
        case kCVPixelFormatType_OneComponent8:
            // Through the array's own buffer: `&out[y * w]` hands memcpy a pointer Swift promises for one element only
            // (an inout to the subscript), and w bytes written through it were the heap corruption two `--masks-check`
            // runs crashed on after 人 (2026-11-13: "memory corruption of free block", in the next view's CALayer).
            out.withUnsafeMutableBytes { dst in
                for y in 0..<h { memcpy(dst.baseAddress! + y * w, base + y * row, w) }
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0..<h {
                let r = (base + y * row).assumingMemoryBound(to: Float.self)
                for x in 0..<w { out[y * w + x] = UInt8((min(max(r[x], 0), 1) * 255).rounded()) }
            }
        case let f: throw SubjectFinder.Failure.failed("a mask of pixel format \(f)")
        }
        return FoundPicture(width: w, height: h, bytes: out)
    }
}

/// A detector that is not there: every request `unavailable`, as on a Mac whose Vision cannot run them (gate 11's
/// path, forced for a check and for the interface's "not available on this Mac").
struct UnavailableDetector: MaskDetector {
    var why = "this Mac's Vision does not run the request"
    func subject(_ image: CGImage) async throws -> FoundPicture? { throw SubjectFinder.Failure.unavailable(why) }
    func persons(_ image: CGImage) async throws -> [FoundPicture] { throw SubjectFinder.Failure.unavailable(why) }
    func people(_ image: CGImage) async throws -> FoundPicture? { throw SubjectFinder.Failure.unavailable(why) }
}
