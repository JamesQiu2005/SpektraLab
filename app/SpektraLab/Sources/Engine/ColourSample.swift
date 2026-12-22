// A reading belongs to the finished SDR pixels, a pin to the photograph.
// Neither placing a pin nor updating its reference writes a FrameEdit.
import CoreGraphics
import Foundation
import simd

struct ColourSample: Equatable, Sendable {
    let rgb: SIMD3<Double>  // mean encoded RGB in the picture's own space, 0...1
    let profile: String
    let lab: SIMD3<Double>  // CIELAB D50 of that mean colour

    func deltaE76(from reference: ColourSample) -> Double {
        simd_distance(lab, reference.lab)
    }

    static func read(_ image: CGImage, at point: CGPoint) -> Self? {
        guard image.width >= 5, image.height >= 5, contains(point),
              let space = image.colorSpace, space.model == .rgb,
              let target = CGColorSpace(name: CGColorSpace.genericLab) else { return nil }
        // Slide the window inward at an edge. Always use 25 pixels.
        func centre(_ p: CGFloat, _ size: Int) -> CGFloat {
            let pixel = min(size - 3, max(2, Int(p * CGFloat(size))))
            return (CGFloat(pixel) + 0.5) / CGFloat(size)
        }
        let p = CGPoint(x: centre(point.x, image.width), y: centre(point.y, image.height))
        guard let mean = NeutralPick.sample(image, at: p, radius: 2),
              let colour = CGColor(colorSpace: space, components: [mean.x, mean.y, mean.z, 1]),
              let values = colour.converted(to: target, intent: .relativeColorimetric, options: nil)?.components,
              values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
        let profile: String
        switch space.name {
        case CGColorSpace.sRGB: profile = "sRGB"
        case CGColorSpace.displayP3: profile = "Display P3"
        case CGColorSpace.adobeRGB1998: profile = "Adobe RGB (1998)"
        default: profile = (space.name as String?) ?? "ICC RGB"
        }
        return Self(rgb: mean, profile: profile, lab: SIMD3(values[0], values[1], values[2]))
    }

    static func contains(_ p: CGPoint) -> Bool {
        (0...1).contains(p.x) && (0...1).contains(p.y)
    }
}

struct ColourPin: Equatable, Sendable {
    let source: CGPoint
    var reference: ColourSample

    // The normalised view excludes pan and zoom, already in the canvas's shown rect.
    func location(in viewToSource: MaskMatrix) -> CGPoint? {
        let p = viewToSource.inverted.apply(source)
        return ColourSample.contains(p) ? p : nil
    }

    func read(_ image: CGImage, finishedToSource: MaskMatrix) -> ColourSample? {
        guard let p = location(in: finishedToSource) else { return nil }
        return ColourSample.read(image, at: p)
    }
}
