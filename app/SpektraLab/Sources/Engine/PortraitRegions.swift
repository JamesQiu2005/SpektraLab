//  PortraitRegions.swift — local selections for a single confirmed face.
//
//  Work only on demand, inside SubjectFinder. All the small feature stencils
//  share one face crop. The only full-frame byte planes we retain are the
//  choices for the currently expanded face. The matte model describes hair,
//  face and exposed body skin. It has no eye, tooth or lip classes. For those
//  we use Vision landmarks, visible pixels and conservative support checks.

import Foundation
import CoreGraphics

enum PortraitRegions {
    typealias Options = [PortraitRegion: FoundResult]

    /// A mixed selection is ONE found part. In particular subtracting or
    /// intersecting it must not successively intersect disjoint regions.
    /// Match the existing overlay's additive fold m + c − m*c.
    static func combined(_ choices: Set<PortraitRegion>, from options: Options) -> FoundResult? {
        guard !choices.contains(.wholePerson) || choices.count == 1 else { return nil }
        let keys = PortraitRegion.allCases.filter(choices.contains)
        guard let key = keys.first, var result = options[key] else { return nil }
        if keys.count == 1 { return result }
        for key in keys.dropFirst() {
            guard let more = options[key], more.tag == result.tag, more.box == result.box,
                  more.mask.instance == result.mask.instance, more.mask.fingerprint == result.mask.fingerprint,
                  more.picture.width == result.picture.width, more.picture.height == result.picture.height,
                  more.picture.bytes.count == result.picture.bytes.count else { return nil }
            let incoming = more.picture.bytes
            result.picture.bytes.withUnsafeMutableBufferPointer { dst in
                for i in dst.indices where incoming[i] != 0 {
                    let a = Int(dst[i]), b = Int(incoming[i])
                    dst[i] = UInt8(a + b - (a * b + 127) / 255)
                }
            }
        }
        let detector = result.mask.isPersonArea ? FoundMask.segmentedPersonDetector : FoundMask.segmentedFaceDetector
        result.mask.detector = detector + "/" + keys.map(\.rawValue).joined(separator: "+")
        return result
    }

    /// Hair and exposed body skin belong to the person. A back view with
    /// no usable face can still offer them. For faces, reuse the existing
    /// face plane and its anchor so mixed selections and old masks re-find
    /// on precisely the same grid as before.
    static func body(_ person: FoundResult, excluding face: FoundResult? = nil, image: CGImage,
                     model: FaceMatteModel, faceArea: Int = 0) throws -> Options {
        guard let extent = person.box,
              let prediction = try? autoreleasepool(invoking: { try model.person(image, bounds: extent) }) else { return [:] }
        let base = face ?? person, plane = base.picture, human = person.picture
        let w = plane.width, h = plane.height
        let sx = CGFloat(w) / CGFloat(image.width), sy = CGFloat(h) / CGFloat(image.height)
        var hair = [UInt8](repeating: 0, count: w*h), body = hair
        var hairPixels = 0, skinPixels = 0
        for y in 0..<h {
            if y % 128 == 0 { try Task.checkCancellation() }
            let y1 = min(human.height - 1, (2*y + 1) * human.height / (2*h))
            let py = (CGFloat(y) + 0.5) / sy
            for x in 0..<w {
                let i = y*w + x
                let x1 = min(human.width - 1, (2*x + 1) * human.width / (2*w))
                let a = min(human.bytes[y1 * human.width + x1], face == nil ? 255 : 255 - plane.bytes[i])
                guard a != 0 else { continue }
                let px = (CGFloat(x) + 0.5) / sx
                hair[i] = UInt8((Float(a) * prediction.hair.value(x: px, y: py)).rounded())
                body[i] = UInt8((Float(a) * prediction.skin.value(x: px, y: py)).rounded())
                if hair[i] >= 128 { hairPixels += 1 }
                if body[i] >= 128 { skinPixels += 1 }
            }
        }
        var result: Options = [:]
        func add(_ key: PortraitRegion, data: [UInt8]) {
            var selection = base
            let detector = face == nil ? FoundMask.segmentedPersonDetector : FoundMask.segmentedFaceDetector
            selection.mask.detector = detector + "/" + key.rawValue
            selection.picture.bytes = data
            result[key] = selection
        }
        // Without a face to estimate the scale, require sufficient pixels
        // with clear support at the scale of its silhouette, even in a crowd.
        let area = face == nil ? Int(extent.width * extent.height * Double(w*h) * 0.08) : faceArea
        if hairPixels >= max(96, area / 20) { add(.hair, data: hair) }
        if skinPixels >= max(120, area / 18) { add(.bodySkin, data: body) }
        return result
    }

    static func make(_ face: PeopleResult.Person, in group: PeopleResult, image: CGImage,
                     model: FaceMatteModel) throws -> Options {
        let base = face.found, plane = base.picture
        var options: Options = [.wholeFace: base]
        guard let features = face.features, features.resolved, let box = base.box,
              let first = features.jaw.first, let last = features.jaw.last else { return options }
        let w = plane.width
        let sx = CGFloat(w) / CGFloat(image.width)
        let span = hypot(first.x - last.x, first.y - last.y)
        let faceWidth = span * sx
        guard faceWidth >= 60, let crop = Crop(image, plane: plane, box: box) else { return options }
        // Keep the box of the parent for Find Again. An iris rectangle could
        // never be matched reliably against the next full face detection.
        func offer(_ key: PortraitRegion, _ data: [UInt8], _ minimum: Int) {
            var count = 0
            for b in data where b >= 128 {
                count += 1
                if count >= minimum { break }
            }
            guard count >= minimum else { return }
            var result = base
            result.mask.detector = FoundMask.segmentedFaceDetector + "/" + key.rawValue
            result.picture.bytes = data
            options[key] = result
        }

        let brows = crop.paint { c in
            c.setLineCap(.round)
            c.setLineJoin(.round)
            c.setLineWidth(span * 0.040)
            for eye in features.eyes where eye.brow.count > 2 {
                c.addLines(between: eye.brow)
                c.strokePath()
            }
        }
        let sockets = crop.paint { c in
            for eye in features.eyes {
                c.addLines(between: eye.contour)
                c.closePath()
                c.fillPath()
            }
        }
        let lips = crop.area(features.lips)
        let mouth = crop.area(features.mouth)
        var exclusion = [UInt8](repeating: 0, count: crop.count)
        for i in exclusion.indices { exclusion[i] = max(brows[i], sockets[i], lips[i]) }
        let skin = crop.mapped { i, a in min(a, 255 - Int(exclusion[i])) }
        let faceArea = max(1, Int(faceWidth * faceWidth))
        offer(.facialSkin, skin, max(100, faceArea / 5))
        let light = crop.mean { i in exclusion[i] == 0 && crop.alpha(i) >= 192 }
        let brow = crop.mapped { i, a in
            let darker = ramp(light - crop.luma(i), from: 4, to: 30)
            return min(a, Int(brows[i]) * darker / 255)
        }
        offer(.eyebrows, brow, max(12, faceArea / 360))
        let lip = crop.mapped { i, a in min(a, Int(lips[i]), 255 - Int(mouth[i])) }
        offer(.lips, lip, max(20, faceArea / 200))
        try Task.checkCancellation()

        // Do not infer teeth from a smile. Require a connected opening with
        // bright, relatively neutral pixels behind the lip boundary.
        if faceWidth >= 95, features.mouth.count >= 5 {
            let teeth = crop.mapped { i, a in
                guard mouth[i] > 0 else { return 0 }
                let bright = ramp(crop.luma(i), from: max(83, light - 25), to: max(123, light + 12))
                let neutral = 255 - ramp(crop.chroma(i), from: 30, to: 65)
                return min(a, Int(lips[i]), Int(mouth[i])) * bright * neutral / 65025
            }
            offer(.teeth, teeth, max(18, faceArea / 420))
        }

        // The visible iris is bounded by both lids. Closed lids, absent
        // pupils or a lack of local contrast cannot support an iris choice.
        if faceWidth >= 96 {
            var iris = [UInt8](repeating: 0, count: crop.count)
            var whites = iris
            for eye in features.eyes {
                guard let pupil = eye.pupil else { continue }
                let width = eye.contour.map { p in
                    eye.contour.reduce(CGFloat.zero) { max($0, hypot(p.x - $1.x, p.y - $1.y)) }
                }.max() ?? 0
                let r = min(width * 0.215, span * 0.055)
                guard r * sx >= 3 else { continue }
                let opening = crop.area(eye.contour)
                let disk = crop.paint { c in c.fillEllipse(in: CGRect(x: pupil.x - r, y: pupil.y - r, width: 2*r, height: 2*r)) }
                let inside = crop.mean { i in opening[i] >= 165 && disk[i] >= 150 && crop.alpha(i) >= 128 }
                let outside = crop.mean { i in opening[i] >= 165 && disk[i] <= 50 && crop.alpha(i) >= 128 }
                guard inside > 0, outside >= inside + 12 else { continue }
                for i in iris.indices where opening[i] != 0 {
                    let a = Int(opening[i])
                    let center = (a * Int(disk[i]) + 127) / 255
                    iris[i] = max(iris[i], UInt8(center))
                    let bright = ramp(crop.luma(i), from: inside + 4, to: max(inside + 16, outside))
                    whites[i] = max(whites[i], UInt8((a - center) * bright / 255))
                }
            }
            offer(.irisAndPupil, crop.mapped { i, a in min(a, Int(iris[i])) }, max(10, faceArea / 900))
            offer(.eyeWhites, crop.mapped { i, a in min(a, Int(whites[i]), 255 - Int(iris[i])) }, max(10, faceArea / 800))
        }

        try Task.checkCancellation()
        if let card = group.portraits.first(where: { $0.face == face.number && $0.allowsBody }),
           let person = group.people.first(where: { $0.number == card.person }) {
            let external = try body(person.found, excluding: base, image: image, model: model, faceArea: faceArea)
            options.merge(external) { kept, _ in kept }
        }
        return options
    }

    private static func ramp(_ v: Int, from lo: Int, to hi: Int) -> Int {
        max(0, min(255, (v - lo) * 255 / max(1, hi - lo)))
    }

    private struct Crop {
        let plane: FoundPicture
        let sx, sy: CGFloat
        let x0, y0, width, height: Int
        let rgb: [UInt8]
        var count: Int { width * height }

        init?(_ source: CGImage, plane: FoundPicture, box: MaskRect) {
            let w = CGFloat(plane.width), h = CGFloat(plane.height)
            let sx = w / CGFloat(source.width), sy = h / CGFloat(source.height)
            let area = CGRect(x: box.x * w, y: box.y * h, width: box.width * w, height: box.height * h)
                .insetBy(dx: -2, dy: -2).integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard !area.isEmpty else { return nil }
            let width = Int(area.width), height = Int(area.height)
            let sourceArea = area.applying(CGAffineTransform(scaleX: 1/sx, y: 1/sy)).integral
            guard let image = source.cropping(to: sourceArea), let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return nil }
            c.interpolationQuality = .high
            c.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let p = c.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
            rgb = Array(UnsafeBufferPointer(start: p, count: width * height * 4))
            self.plane = plane
            self.sx = sx
            self.sy = sy
            self.width = width
            self.height = height
            x0 = Int(area.minX)
            y0 = Int(area.minY)
        }

        func paint(_ draw: (CGContext) -> Void) -> [UInt8] {
            var values = [UInt8](repeating: 0, count: count)
            values.withUnsafeMutableBytes { p in
                guard let c = CGContext(data: p.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
                // Bitmap contexts draw from the lower left. The stored first
                // row and all the landmarks use the upper left of this crop.
                c.translateBy(x: 0, y: CGFloat(height))
                c.scaleBy(x: 1, y: -1)
                c.translateBy(x: -CGFloat(x0), y: -CGFloat(y0))
                c.scaleBy(x: sx, y: sy)
                c.setFillColor(gray: 1, alpha: 1)
                c.setStrokeColor(gray: 1, alpha: 1)
                draw(c)
            }
            return values
        }

        func area(_ points: [CGPoint]) -> [UInt8] {
            paint { c in
                guard points.count >= 3 else { return }
                c.addLines(between: points)
                c.closePath()
                c.fillPath()
            }
        }

        func index(_ i: Int) -> Int { (i / width + y0) * plane.width + x0 + i % width }
        func alpha(_ i: Int) -> Int { Int(plane.bytes[index(i)]) }
        func luma(_ i: Int) -> Int {
            let j = i * 4
            return (54 * Int(rgb[j]) + 183 * Int(rgb[j+1]) + 19 * Int(rgb[j+2])) >> 8
        }
        func chroma(_ i: Int) -> Int {
            let j = i * 4
            return Int(max(rgb[j], rgb[j+1], rgb[j+2]) - min(rgb[j], rgb[j+1], rgb[j+2]))
        }
        func mean(_ sample: (Int) -> Bool) -> Int {
            var sum = 0, n = 0
            for i in 0..<count where sample(i) {
                sum += luma(i)
                n += 1
            }
            return n >= 4 ? sum / n : 0
        }

        func mapped(_ value: (Int, Int) -> Int) -> [UInt8] {
            var data = [UInt8](repeating: 0, count: plane.bytes.count)
            for i in 0..<count {
                let j = index(i), a = Int(plane.bytes[j])
                if a != 0 { data[j] = UInt8(clamping: value(i, a)) }
            }
            return data
        }
    }
}
