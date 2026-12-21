//  HalationRings.swift — concentric measurements on a developed SDR preview.
import CoreGraphics
import Foundation

struct HalationRings {
    struct Reading {
        let y: Double
        let uv: SIMD2<Double>?
        let count: Int

        init(sum: SIMD3<Double>, count: Int) {
            self.count = count
            let rgb = sum / Double(count)
            // Linear sRGB to CIE XYZ (D65). Compute chromaticity after spatial averaging.
            let x = 0.4124 * rgb.x + 0.3576 * rgb.y + 0.1805 * rgb.z
            y = 0.2126 * rgb.x + 0.7152 * rgb.y + 0.0722 * rgb.z
            let z = 0.0193 * rgb.x + 0.1192 * rgb.y + 0.9505 * rgb.z
            let d = x + 15 * y + 3 * z
            uv = d > 1e-7 ? SIMD2(4 * x, 9 * y) / d : nil
        }

        func shift(from reference: Reading) -> SIMD2<Double>? {
            guard let uv, let baseline = reference.uv else { return nil }
            return uv - baseline
        }
    }

    let inner: Reading
    let outer: Reading
    let clipped: Bool
    let possibleNeighbour: Bool
    let weakCore: Bool

    /// Top-left unit coordinates. Reject incomplete circles, including the 3r…4r guard band.
    static func sample(_ image: CGImage, at point: CGPoint, radius r: Int) -> Self? {
        guard (1...40).contains(r), (0...1).contains(point.x), (0...1).contains(point.y),
              let profile = image.colorSpace, profile.model == .rgb,
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let h = 4 * r, w = 2 * h + 1
        let x = Int(point.x * CGFloat(image.width)), y = Int(point.y * CGFloat(image.height))
        guard x >= h, y >= h, x + h < image.width, y + h < image.height,
              let patch = image.cropping(to: CGRect(x: x - h, y: y - h, width: w, height: w)) else { return nil }

        // Check channel limits in the preview's own gamut, before conversion to linear sRGB.
        func pixels(_ space: CGColorSpace) -> CGContext? {
            let flags = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let ctx = CGContext(data: nil, width: w, height: w, bitsPerComponent: 32,
                                      bytesPerRow: w * 16, space: space, bitmapInfo: flags) else { return nil }
            ctx.interpolationQuality = .none
            ctx.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: w))
            return ctx
        }
        guard let source = pixels(profile), let converted = pixels(linear),
              let raw = source.data?.assumingMemoryBound(to: SIMD4<Float>.self),
              let rgb = converted.data?.assumingMemoryBound(to: SIMD4<Float>.self) else { return nil }
        defer { withExtendedLifetime((source, converted)) {} }
        var sums = Array(repeating: SIMD3<Double>.zero, count: 4)
        var counts = [Int](repeating: 0, count: 4)
        var peaks = [Double](repeating: 0, count: 4)
        var clipped = false
        for dy in -h...h {
            for dx in -h...h {
                let d = dx * dx + dy * dy
                guard d < h * h else { continue }
                let i = (dy + h) * w + dx + h
                let p = rgb[i]
                guard p.w > 0 else { return nil }
                let color = SIMD3(Double(p.x), Double(p.y), Double(p.z)) / Double(p.w)
                let band = d < r*r ? 0 : d < 4*r*r ? 1 : d < 9*r*r ? 2 : 3
                if band == 0 {
                    let q = raw[i]
                    if max(q.x, q.y, q.z) >= 0.9999 * q.w { clipped = true }
                }
                sums[band] += color
                counts[band] += 1
                let luminance = 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z
                peaks[band] = max(peaks[band], luminance)
            }
        }
        let bands = (0...3).map { Reading(sum: sums[$0], count: counts[$0]) }
        // A local highlight much brighter than its band can contaminate the measurement.
        let neighbour = (1...3).contains { peaks[$0] > max(0.05, peaks[0] * 0.35, bands[$0].y * 3) }
        return Self(inner: bands[1], outer: bands[2], clipped: clipped, possibleNeighbour: neighbour,
                    weakCore: bands[0].y <= max(0.02, bands[1].y, bands[2].y))
    }
}
