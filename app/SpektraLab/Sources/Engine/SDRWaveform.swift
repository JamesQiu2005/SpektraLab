import Foundation
import CoreGraphics

/// Horizontal position vs. linear light on the finished SDR picture.
/// RGB is expressed in linear sRGB primaries. Keep wide-gamut components
/// unclipped until after computing Y, then limit only the scope's display.
struct SDRWaveform: Sendable {
    enum Channel: Int, CaseIterable { case y, red, green, blue }
    static let columns = 256
    static let levels = 101
    private var counts = [UInt32](repeating: 0, count: 4 * columns * levels)

    subscript(_ channel: Channel, _ column: Int, _ level: Int) -> UInt32 {
        counts[(channel.rawValue * Self.columns + column) * Self.levels + level]
    }

    private mutating func add(_ value: Float, _ channel: Channel, _ x: Int) {
        let level = Int((min(1, max(0, value)) * 100).rounded())
        counts[(channel.rawValue * Self.columns + x) * Self.levels + level] += 1
    }

    /// Work on the colour-managed preview in bounded strips. The picture already includes
    /// Develop geometry. Edit's print crop is applied only when drawing it.
    static func measure(_ image: CGImage, viewToImage: MaskMatrix = .identity) -> Self? {
        guard image.colorSpace?.model == .rgb,
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let w = image.width, h = image.height
        let strip = min(h, max(1, 524288 / w))
        let format = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: strip, bitsPerComponent: 32,
                                  bytesPerRow: w * 16, space: space, bitmapInfo: format),
              let data = ctx.data else { return nil }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        let pixels = data.assumingMemoryBound(to: SIMD4<Float>.self)
        let imageToView = viewToImage.inverted
        let uncut = viewToImage == .identity
        var result = Self()
        // Every source pixel contributes, even a single bright hair between two plot columns.
        for top in stride(from: 0, to: h, by: strip) {
            if Task.isCancelled { return nil }
            ctx.draw(image, in: CGRect(x: 0, y: strip + top - h, width: w, height: h))
            for row in 0..<min(strip, h - top) {
                if Task.isCancelled { return nil }
                let y = (Double(top + row) + 0.5) / Double(h)
                for x in 0..<w {
                    let column: Int
                    if uncut {
                        column = (2 * x + 1) * columns / (2 * w)
                    } else {
                        let p = imageToView.apply(CGPoint(x: (Double(x) + 0.5) / Double(w), y: y))
                        guard (0..<1).contains(p.x), (0..<1).contains(p.y) else { continue }
                        column = Int(p.x * CGFloat(columns))
                    }
                    let rgb = pixels[row * w + x]
                    guard rgb.w > 0, rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else { continue }
                    let r = rgb.x / rgb.w, g = rgb.y / rgb.w, b = rgb.z / rgb.w
                    result.add(0.2126 * r + 0.7152 * g + 0.0722 * b, .y, column)
                    result.add(r, .red, column)
                    result.add(g, .green, column)
                    result.add(b, .blue, column)
                }
            }
        }
        // A tiny image or tight crop can have fewer pixels across than the plot.
        // Expand each populated column to its nearest empty neighbours.
        let populated = (0..<columns).filter { x in (0..<levels).contains { result[.y, x, $0] > 0 } }
        if !populated.isEmpty && populated.count < columns {
            var k = 0
            for x in 0..<columns {
                if k + 1 < populated.count && abs(x - populated[k + 1]) <= abs(x - populated[k]) { k += 1 }
                let from = populated[k]
                guard from != x else { continue }
                for c in Channel.allCases {
                    let src = (c.rawValue * columns + from) * levels
                    let dst = (c.rawValue * columns + x) * levels
                    for i in 0..<levels { result.counts[dst + i] = result.counts[src + i] }
                }
            }
        }
        return result
    }
}

extension SDRWaveform {
    /// Draw the density once, off the UI thread. Leave sparse highlights visible.
    func raster(parade: Bool) -> CGImage? {
        let channels: [Channel] = parade ? [.red, .green, .blue] : [.y]
        let colors: [[UInt8]] = [[230, 237, 242], [255, 103, 95], [112, 221, 146], [102, 165, 255]]
        let width = Self.columns * channels.count
        var bytes = [UInt8](repeating: 0, count: width * Self.levels * 4)
        for (i, channel) in channels.enumerated() {
            let rgb = colors[channel.rawValue]
            for x in 0..<Self.columns {
                if Task.isCancelled { return nil }
                for level in 0..<Self.levels {
                    let n = self[channel, x, level]
                    guard n > 0 else { continue }
                    let offset = ((Self.levels - 1 - level) * width + i * Self.columns + x) * 4
                    bytes[offset] = rgb[0]
                    bytes[offset + 1] = rgb[1]
                    bytes[offset + 2] = rgb[2]
                    bytes[offset + 3] = UInt8(min(255, 48 + 20 * log2(Double(n) + 1)))
                }
            }
        }
        guard let profile = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: Self.levels, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: profile, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
