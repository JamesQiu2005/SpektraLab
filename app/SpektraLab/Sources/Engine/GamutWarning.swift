import CoreGraphics
import Foundation

/// Pixel centres in the visible finished crop, addressed in the unturned working render.
struct GamutSampleGrid: Sendable {
    let width: Int
    let height: Int
    let sourceWidth: Int
    let sourceHeight: Int
    let offsets: [Int]

    init?(width w: Int, height h: Int, turnsAfter: Int, crop: Geometry) {
        guard w > 0, h > 0, !w.multipliedReportingOverflow(by: h).overflow,
              !crop.hasPerspective, crop.crop.width > 0, crop.crop.height > 0,
              crop.crop.width <= 1, crop.crop.height <= 1, crop.angle.isFinite else { return nil }
        let size = turnsAfter.isMultiple(of: 2) ? CGSize(width: w, height: h) : CGSize(width: h, height: w)
        let visible = crop.outputSize(for: size)
        let scale = min(1, 256 / max(visible.width, visible.height))
        width = max(1, Int((visible.width * scale).rounded()))
        height = max(1, Int((visible.height * scale).rounded()))
        sourceWidth = w
        sourceHeight = h
        var turn = Geometry()
        turn.quarterTurns = turnsAfter
        let raw = CGSize(width: w, height: h)
        // Inverse turns and centring may return a boundary a few ulps below
        // the exact pixel. Use the same half-open cell in every orientation.
        func cell(_ fraction: Double, _ extent: Int) -> Int {
            let value = fraction * Double(extent)
            let nearest = value.rounded()
            let snapped = abs(value - nearest) <= 8 * Double(extent).ulp ? nearest : value
            return min(extent - 1, Int(snapped))
        }
        var samples: [Int] = []
        samples.reserveCapacity(width * height)
        for row in 0..<height {
            guard !Task.isCancelled else { return nil }
            for col in 0..<width {
                let uv = CGPoint(x: (Double(col) + 0.5) / Double(width), y: (Double(row) + 0.5) / Double(height))
                let finished = crop.sourcePoint(forOutput: uv, imageSize: size)
                let point = turn.sourcePoint(forOutput: finished, imageSize: raw)
                guard point.x >= 0, point.x < 1, point.y >= 0, point.y < 1 else { return nil }
                samples.append(cell(point.y, h) * w + cell(point.x, w))
            }
        }
        offsets = samples
    }
}

/// The source of a sample (working render or tagged preview) is identified beside the toggle.
struct GamutWarningMap: Sendable {
    let width: Int
    let height: Int
    let flags: [UInt8]
    let count: Int
    var fraction: Double { Double(count) / Double(flags.count) }

    /// Reserve 0% and 100% for an empty or completely marked grid.
    static func areaLabel(_ fraction: Double, locale: Locale) -> String {
        let style = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(1)).locale(locale)
        if fraction > 0 && fraction <= 0.0005 { return "<" + 0.001.formatted(style) }
        if fraction < 1 && fraction >= 0.9995 { return ">" + 0.999.formatted(style) }
        return fraction.formatted(style)
    }

    init?(width: Int, height: Int, linear: ArraySlice<SIMD4<Float>>, white: SIMD3<Double>) {
        guard (1...256).contains(width), (1...256).contains(height),
              width * height == linear.count,
              (0..<3).allSatisfy({ white[$0].isFinite && white[$0] > 0 }) else { return nil }
        var mask = [UInt8]()
        mask.reserveCapacity(linear.count)
        var hits = 0
        // Allow for measured white-point rounding in the engine matrix.
        let limit = SIMD3(max(1, white.x), max(1, white.y), max(1, white.z)) + 1e-6
        for sample in linear {
            guard sample.x.isFinite, sample.y.isFinite, sample.z.isFinite else { return nil }
            let rgb = SIMD3(Double(sample.x), Double(sample.y), Double(sample.z))
            let outside = rgb.min() < -1e-6 || (rgb - limit).max() > 0
            mask.append(outside ? 255 : 0)
            if outside { hits += 1 }
        }
        self.width = width
        self.height = height
        flags = mask
        count = hits
    }
}


extension GamutWarningMap {
    /// Screen decoration. The four subpixels per axis keep even isolated hits visible.
    func hatching() -> CGImage? {
        let w = width * 4, h = height * 4
        var rgba = [UInt8](repeating: 0, count: w*h*4)
        for y in 0..<h {
            guard !Task.isCancelled else { return nil }
            for x in 0..<w where flags[(y/4)*width+x/4] != 0 {
                let phase = (x+y)%8
                guard phase < 4 else { continue }
                let i = 4*(y*w+x)
                if phase < 2 {
                    rgba[i] = 255
                    rgba[i+1] = 255
                    rgba[i+2] = 255
                }
                rgba[i+3] = 215
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: w*4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension GamutSampleGrid {
    /// Sample the tagged preview *before* the viewer proofs it. Limit temporary storage to 8 MiB.
    static func preview(_ source: CGImage, crop: Geometry) -> (Int, Int, [SIMD4<Float>])? {
        let scale = min(1, 1024 / Double(max(source.width, source.height)))
        let w = max(1, Int((Double(source.width) * scale).rounded()))
        let h = max(1, Int((Double(source.height) * scale).rounded()))
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        guard let grid = Self(width: w, height: h, turnsAfter: 0, crop: crop),
              let space = CGColorSpace(name: CGColorSpace.displayP3), source.colorSpace != nil,
              let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16,
                                     bytesPerRow: 8*w, space: space, bitmapInfo: flags),
              let data = bitmap.data else { return nil }
        bitmap.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        return withExtendedLifetime(bitmap) {
            let pixels = data.assumingMemoryBound(to: UInt16.self)
            let values = grid.offsets.map { p in
                SIMD4<Float>(Float(pixels[4*p]) / 65535, Float(pixels[4*p+1]) / 65535,
                             Float(pixels[4*p+2]) / 65535, 1)
            }
            return (grid.width, grid.height, values)
        }
    }
}

extension GamutWarningMap {
    /// Match OutputTransform's row-major matrix and decode *before* gamut compression.
    init?(width: Int, height: Int, pixels: [SIMD4<Float>], matrix: [Float], displayP3: Bool) {
        guard matrix.count == 9 else { return nil }
        let m = matrix.map(Double.init)
        let a = SIMD3(m[0], m[3], m[6]), b = SIMD3(m[1], m[4], m[7]), c = SIMD3(m[2], m[5], m[8])
        func decode(_ x: Float) -> Double {
            let v = Double(x)
            if displayP3 { return v <= 0.040449936 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return v < 0.03125 ? v / 16 : pow(v, 1.8)
        }
        let linear: [SIMD4<Float>] = pixels.map { v in
            let rgb = a * decode(v.x) + b * decode(v.y) + c * decode(v.z)
            return SIMD4(Float(rgb.x), Float(rgb.y), Float(rgb.z), 1)
        }
        self.init(width: width, height: height, linear: linear[...], white: a+b+c)
    }
}
