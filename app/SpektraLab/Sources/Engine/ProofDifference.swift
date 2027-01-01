// SDR preview differences, not an analysis of the original working-space pixels.
// Compare corresponding samples of a P3 picture and its tagged output proof.
import CoreGraphics
import Foundation

struct ProofDifference: Sendable {
    let width: Int
    let height: Int
    let values: [Double]

    func fraction(above threshold: Double) -> Double {
        Double(values.count(where: { $0 > threshold })) / Double(values.count)
    }

    /// Reserve the endpoints for a truly empty band or a full frame.
    func areaLabel(above threshold: Double) -> String {
        let percent = 100 * fraction(above: threshold)
        if percent > 0 && percent < 0.05 { return "<0.1%" }
        if percent < 100 && percent >= 99.95 { return ">99.9%" }
        return String(format: "%.1f%%", percent)
    }

    /// Transparent up to 1, then blue, gold and red above 1, 2 and 5 respectively.
    /// Keep the photograph visible underneath. The legend uses the same RGB values.
    static let bands: [(limit: Double, colour: SIMD4<UInt8>)] = [
        (1, SIMD4(54, 161, 255, 145)), (2, SIMD4(255, 193, 48, 185)), (5, SIMD4(251, 65, 73, 215))
    ]

    func overlay() -> CGImage? {
        let pixels: [SIMD4<UInt8>] = values.map { value in
            Self.bands.last(where: { value > $0.limit })?.colour ?? .zero
        }
        let data = pixels.withUnsafeBytes { Data($0) }
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Both overlays sample the same visible rectangle even when the decoded preview is smaller.
    static func sampleSize(_ output: CGSize) -> (width: Int, height: Int) {
        let scale = min(1, 256 / max(output.width, output.height))
        return (max(1, Int((output.width * scale).rounded())), max(1, Int((output.height * scale).rounded())))
    }

    /// A missing proof is never a zero difference. Callers must distinguish a real identity
    /// transform from the untransformed fallback used while a proof is being prepared.
    static func measure(_ source: CGImage, proof: CGImage?, crop: Geometry = Geometry(),
                        referenceSize: CGSize? = nil) -> ProofDifference? {
        guard !crop.hasPerspective, let proof, source.width == proof.width, source.height == proof.height,
              source.width > 0, source.height > 0 else { return nil }
        let size = referenceSize ?? CGSize(width: source.width, height: source.height)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let output = crop.outputSize(for: size)
        guard output.width.isFinite, output.height.isFinite, output.width > 0, output.height > 0 else { return nil }
        let (w, h) = sampleSize(output)
        let transform = crop.outputToSourceTransform(imageSize: size).inverted()
        guard let a = samples(source, w, h, output, size, transform), !Task.isCancelled,
              let b = samples(proof, w, h, output, size, transform) else { return nil }
        var values: [Double] = []
        values.reserveCapacity(w * h)
        for i in 0..<(w * h) {
            if i % w == 0 && Task.isCancelled { return nil }
            guard let p = lab(a[i]), let q = lab(b[i]) else { return nil }
            values.append(delta(p, q))
        }
        return ProofDifference(width: w, height: h, values: values)
    }

    // The extended float buffer preserves colours outside sRGB, including P3 red.
    private static func samples(_ image: CGImage, _ w: Int, _ h: Int, _ output: CGSize, _ size: CGSize,
                                _ transform: CGAffineTransform) -> [SIMD4<Float>]? {
        guard image.colorSpace?.model == .rgb, let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
        let ok = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 32,
                                          bytesPerRow: w * 16, space: space, bitmapInfo: flags) else { return false }
            context.interpolationQuality = .medium
            context.setBlendMode(.copy)
            // Crop coordinates start at the top left, CGContext draws from the bottom left.
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: CGFloat(w) / output.width, y: -CGFloat(h) / output.height)
            context.concatenate(transform)
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: size))
            return true
        }
        return ok ? pixels : nil
    }

    /// Linear sRGB to Bradford-adapted D50 XYZ, then CIELAB. Reject transparent samples
    /// rather than reporting the difference between two unspecified backgrounds.
    static func lab(_ pixel: SIMD4<Float>) -> SIMD3<Double>? {
        guard pixel.w >= 0.999, pixel.x.isFinite, pixel.y.isFinite, pixel.z.isFinite else { return nil }
        let r = Double(pixel.x), g = Double(pixel.y), b = Double(pixel.z)
        func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
        let x = f((0.4360747 * r + 0.3850649 * g + 0.1430804 * b) / 0.96422)
        let y = f(0.2225045 * r + 0.7168786 * g + 0.0606169 * b)
        let z = f((0.0139322 * r + 0.0971045 * g + 0.7141733 * b) / 0.82521)
        return SIMD3(116 * y - 16, 500 * (x - y), 200 * (y - z))
    }

    /// CIEDE2000, unit parametric factors. Hue angles in degrees.
    /// Sharma, Wu & Dalal (2005), doi:10.1002/col.20070.
    static func delta(_ p: SIMD3<Double>, _ q: SIMD3<Double>) -> Double {
        let rad = Double.pi / 180
        func chromaFactor(_ c: Double) -> Double {
            let k = pow(c / 25, 7)
            return sqrt(k / (1 + k))
        }
        let mean = (hypot(p.y, p.z) + hypot(q.y, q.z)) / 2
        let stretch = 1 + (1 - chromaFactor(mean)) / 2
        func polar(_ v: SIMD3<Double>) -> (Double, Double) {
            let a = v.y * stretch, c = hypot(a, v.z)
            let hue = c == 0 ? 0 : atan2(v.z, a) / rad
            return (c, hue < 0 ? hue + 360 : hue)
        }
        let (c1, h1) = polar(p), (c2, h2) = polar(q)
        let c = (c1 + c2) / 2
        let sum = h1 + h2
        let angle: Double, hue: Double
        if c1 * c2 == 0 {
            angle = 0
            hue = sum
        } else if abs(h2 - h1) <= 180 + 1e-12 {
            angle = h2 - h1
            hue = sum / 2
        } else {
            angle = h2 - h1 + (h2 > h1 ? -360 : 360)
            hue = (sum + (sum < 360 ? 360 : -360)) / 2
        }
        let t = 1 - 0.17 * cos((hue - 30) * rad) + 0.24 * cos(2 * hue * rad)
            + 0.32 * cos((3 * hue + 6) * rad) - 0.20 * cos((4 * hue - 63) * rad)
        let d = (p.x + q.x) / 2 - 50
        let l = (q.x - p.x) / (1 + 0.015 * d * d / sqrt(20 + d * d))
        let chroma = (c2 - c1) / (1 + 0.045 * c)
        let h = 2 * sqrt(c1 * c2) * sin(angle * rad / 2) / (1 + 0.015 * c * t)
        let rotation = -2 * chromaFactor(c) * sin(60 * rad * exp(-pow((hue - 275) / 25, 2)))
        return sqrt(l * l + chroma * chroma + h * h + rotation * chroma * h)
    }
}
