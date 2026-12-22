// RawNegative.swift — a photographed colour negative, before the simulated film path.
//
// Decode with highlight headroom: compatible16 can clip a clear border at the
// white balance step even when none of the sensor channels clipped. Undo the
// camera-to-ProPhoto matrix *before* forming transmission ratios. Channel gains
// cancel between the image and the base in this one decode. Camera channels
// treated as linear sRGB are a starting point, not a measured emulsion profile.
import ColorSync
import CoreImage
import ImageIO
import CryptoKit
import Foundation
import simd
import os

struct RawNegative {
    typealias RGB = SIMD3<Float>
    struct Adjustment: Equatable, Sendable, Codable {
        enum CodingKeys: String, CodingKey {
            case box = "box", gamma = "gamma", span = "span", balanceEV = "balanceEV"
        }
        let box: Region
        var gamma: Float = 0.65
        var span: Float = 60
        var balanceEV = RGB.zero
    }

    /// The helper opens the path again to check the original Bayer sites.
    /// Reject replacements or in-place changes between these two reads.
    private struct Version: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds, nanos, changeSeconds, changeNanos: Int
        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
        }
    }
    private let version: Version

    // Coordinates use pixel edges, top left, after orientation and camera crop.
    // Bayer site order and black/white levels are in the original visible raster.
    struct Region: Sendable, Equatable, Codable {
        enum CodingKeys: String, CodingKey { case x = "x", y = "y", width = "width", height = "height" }
        let x, y, width, height: Int
        func inside(_ w: Int, _ h: Int) -> Bool {
            width > 0 && height > 0 && x >= 0 && y >= 0 && width <= w && height <= h && x <= w - width
                && y <= h - height
        }
    }

    private struct NegativeRaster {
        let w, h, orientation: Int
        let crop: Region
        let path: String

        func selection(_ r: Region) throws -> (sites: [Sites], width: Int, height: Int) {
            guard w > 0, h > 0, w <= 65535, h <= 65535 else { throw SampleError.unsupported }
            let turned = orientation == 6 || orientation == 8
            guard crop.inside(turned ? h : w, turned ? w : h), r.inside(crop.width, crop.height) else {
                throw SampleError.outside
            }
            let x = r.x + crop.x
            let y = r.y + crop.y
            let left: Int
            let top: Int
            switch orientation {
            case 1: (left, top) = (x, y)
            case 3: (left, top) = (w - x - r.width, h - y - r.height)
            case 6: (left, top) = (y, h - x - r.width)
            case 8: (left, top) = (w - y - r.height, x)
            default: throw SampleError.unsupported
            }
            let columns = turned ? r.height : r.width
            let rows = turned ? r.width : r.height
            // Keep only whole native Bayer cells, never round outside the selection.
            let x0 = left + (left & 1)
            let y0 = top + (top & 1)
            let nx = (left + columns - x0) / 2
            let ny = (top + rows - y0) / 2
            guard nx > 0, ny > 0, nx * ny <= 16384 else { throw SampleError.tooSmall }
            let rect = [x0, y0, 2 * nx, 2 * ny]
            let reply = try LibRawDecode.run(["sample-bayer", path] + rect.map(String.init))
            guard reply["ok"] as? Bool == true, reply["rect"] as? [Int] == rect,
                let order = reply["order"] as? [Int], order.sorted() == [0, 1, 2, 3],
                let black = reply["black"] as? [Int], let white = reply["white"] as? [Int],
                black.count == 4, white.count == 4,
                (0..<4).allSatisfy({ black[$0] >= 0 && white[$0] <= 65535 && white[$0] > black[$0] }),
                let raw = reply["samples"] as? [UInt16], raw.count == nx * ny * 4
            else { throw SampleError.unsupported }

            var output = [Sites]()
            output.reserveCapacity(nx * ny)
            for j in 0..<ny {
                for i in 0..<nx {
                    var value = Sites.zero
                    for k in 0..<4 {
                        let pixel = (2 * j + k / 2) * 2 * nx + 2 * i + k % 2
                        let code = Int(raw[pixel])
                        let c = order[k]
                        value[c] = Float(code - black[c]) / Float(white[c] - black[c])
                    }
                    output.append(value)
                }
            }

            return (output, nx, ny)
        }
    }

    enum SampleError: Error { case missing, clipped, uneven, invalid, unsupported, missingScanProfile, outside, tooSmall, changed }
    typealias Sites = SIMD4<Float>
    static func validateBorder(_ raw: [Sites], width: Int, height: Int) throws {
        let side = 4
        guard width >= side, height >= side,
            raw.count / width == height, raw.count % width == 0,
            (width / side) * (height / side) >= 25
        else { throw SampleError.missing }
        var cells = [Sites]()
        // Partition the entire rectangle. Retain the final row and column of
        // complete sites, even when the dimensions are not multiples of side.
        let nx = width / side
        let ny = height / side
        for j in 0..<ny {
            let y = j * height / ny
            let endY = (j + 1) * height / ny
            for i in 0..<nx {
                let x = i * width / nx
                let endX = (i + 1) * width / nx
                var sum = Sites.zero
                for dy in 0..<(endY - y) {
                    for dx in 0..<(endX - x) {
                        let pixel = raw[(y + dy) * width + x + dx]
                        for k in 0..<4 {
                            guard pixel[k].isFinite else { throw SampleError.invalid }
                            guard pixel[k] > 0, pixel[k] < 0.999 else { throw SampleError.clipped }
                        }
                        sum += pixel
                    }
                }
                cells.append(sum / Float((endX - x) * (endY - y)))
            }
        }
        var result = Sites.zero
        for k in 0..<4 {
            let values = cells.map { $0[k] }.sorted()
            let m = values.count / 2
            let median = (values[m] + values[(values.count - 1) / 2]) / 2
            guard values[9 * values.count / 10] - values[values.count / 10] < 0.03 * median else {
                throw SampleError.uneven
            }
            result[k] = median
        }
        // Check each position within a block separately. A repeating pattern
        // can disappear entirely from the block means.
        if side > 1 {
            for k in 0..<4 {
                for row in 0..<side {
                    for col in 0..<side {
                        var phase = [Float]()
                        for y in stride(from: row, to: height, by: side) {
                            for x in stride(from: col, to: width, by: side) {
                                phase.append(raw[y * width + x][k])
                            }
                        }
                        phase.sort()
                        let m = (phase[phase.count / 2] + phase[(phase.count - 1) / 2]) / 2
                        guard abs(m - result[k]) < 0.03 * result[k] else { throw SampleError.uneven }
                    }
                }
            }
        }
    }

    private let path: String
    let width, height: Int
    private let sensor: NegativeRaster?
    private let data: Data
    private let inverse: simd_float3x3

    static func isTIFF(_ url: URL) -> Bool {
        ["tif", "tiff"].contains(url.pathExtension.lowercased())
    }

    // ColorSync does not always give LittleCMS sRGB a named CGColorSpace.
    // Admit only its D50 matrix and parametric sRGB curves. A display name
    // alone cannot identify the transform. Exclude LUTs and other overrides.
    private static func isMatrixSRGB(_ space: CGColorSpace) -> Bool {
        guard space.model == .rgb, let data = space.copyICCData(),
              let profile = ColorSyncProfileCreate(data, nil)?.takeRetainedValue(),
              let keys = ColorSyncProfileCopyTagSignatures(profile)?.takeRetainedValue() as? [String],
              Set(keys).isSubset(of: ["desc", "cprt", "wtpt", "chad", "chrm",
                                      "rXYZ", "gXYZ", "bXYZ", "rTRC", "gTRC", "bTRC"]) else { return false }
        // ICC XYZ and parametricCurveType coefficients use big-endian s15Fixed16.
        func matches(_ key: String, _ type: String, _ values: [Double]) -> Bool {
            guard let tag = ColorSyncProfileCopyTag(profile, key as CFString)?.takeRetainedValue() else { return false }
            var expected = Data(type.utf8)
            expected.append(contentsOf: [0, 0, 0, 0])
            if type == "para" { expected.append(contentsOf: [0, 3, 0, 0]) }
            for value in values {
                withUnsafeBytes(of: Int32((value * 65536).rounded()).bigEndian) { expected.append(contentsOf: $0) }
            }
            return expected == tag as Data
        }
        let curve = [2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045]
        return matches("wtpt", "XYZ ", [0.9642, 1, 0.8249])
            && matches("rXYZ", "XYZ ", [0.43604, 0.22249, 0.01392])
            && matches("gXYZ", "XYZ ", [0.38512, 0.71690, 0.097061])
            && matches("bXYZ", "XYZ ", [0.14305, 0.06061, 0.71391])
            && ["rTRC", "gTRC", "bTRC"].allSatisfy { matches($0, "para", curve) }
    }

    /// A single tagged, opaque RGB scan. Linearize its transfer curve without
    /// mixing the channels before dividing out the orange mask. ImageIO can
    /// assign sRGB to an untagged scan, so require an explicit profile too.
    private static func scan(_ url: URL) throws -> (Int, Int, Data) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? == "public.tiff", CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              info[kCGImagePropertyDepth as String] as? Int == 16,
              let w = info[kCGImagePropertyPixelWidth as String] as? Int,
              let h = info[kCGImagePropertyPixelHeight as String] as? Int,
              (1...65535).contains(w), (1...65535).contains(h), w * h <= 100_000_000 else { throw SampleError.unsupported }
        guard info[kCGImagePropertyProfileName as String] != nil else {
            guard info[kCGImagePropertyColorModel as String] as? String == "RGB" else { throw SampleError.unsupported }
            throw SampleError.missingScanProfile
        }
        guard let cg = CGImageSourceCreateImageAtIndex(source, 0, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              cg.width == w, cg.height == h, cg.bitsPerComponent == 16,
              !cg.bitmapInfo.contains(.floatComponents), let space = cg.colorSpace,
              let linear = CGColorSpace(name: CGColorSpace.linearSRGB),
              CFEqual(space, linear) || space.name == CGColorSpace.sRGB || isMatrixSRGB(space) else { throw SampleError.unsupported }
        let orientation = info[kCGImagePropertyOrientation as String] as? Int ?? 1
        guard (1...8).contains(orientation) else { throw SampleError.unsupported }
        let image = CIImage(cgImage: cg).oriented(forExifOrientation: Int32(orientation))
        let width = Int(image.extent.width), height = Int(image.extent.height)
        let context = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf,
                                          .cacheIntermediates: false])
        var data = Data(count: width * height * 16)
        try data.withUnsafeMutableBytes { bytes in
            context.render(image, toBitmap: bytes.baseAddress!, rowBytes: width * 16, bounds: image.extent,
                           format: .RGBAf, colorSpace: linear)
            guard bytes.bindMemory(to: SIMD4<Float>.self).allSatisfy({ $0.w == 1 }) else {
                throw SampleError.unsupported
            }
        }
        return (width, height, data)
    }

    init(_ url: URL) throws {
        path = url.path
        guard let version = Version(url) else { throw SampleError.changed }
        self.version = version
        if Self.isTIFF(url) {
            (width, height, data) = try Self.scan(url)
            guard Version(url) == version else { throw SampleError.changed }
            sensor = nil
            inverse = matrix_identity_float3x3
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let probe = try LibRawDecode.run(["probe", path])
        let result = try LibRawDecode.run([
            "decode", path, file.path, "--mode", "headroom", "--crop", "camera", "--rgba",
        ])
        guard let sizes = probe["sizes"] as? [String: Any], let visible = sizes["visible"] as? [Int],
            visible.count == 2,
            result["ok"] as? Bool == true, result["mode"] as? String == "headroom",
            result["channels"] as? Int == 4, let w = result["width"] as? Int, let h = result["height"] as? Int,
            (1...65535).contains(w), (1...65535).contains(h),
            let camera = result["camera"] as? [String: Any], let orientation = camera["orientation"] as? Int,
            let crop = result["crop"] as? [String: Any], let applied = crop["applied"] as? Bool,
            let cal = result["calibration"] as? [String: Any], let m = cal["camera_to_output"] as? [Double],
            m.count == 12, m.allSatisfy({ $0.isFinite }), cal["colour_channels"] as? Int == 3
        else {
            throw SampleError.unsupported
        }
        guard Version(url) == version else { throw SampleError.changed }
        let rect = applied ? (crop["rect"] as? [Int] ?? []) : [0, 0, w, h]
        guard rect.count == 4, rect[2] == w, rect[3] == h else { throw SampleError.invalid }
        let matrix = simd_float3x3(rows: [0, 4, 8].map { RGB(Float(m[$0]), Float(m[$0 + 1]), Float(m[$0 + 2])) })
        guard abs(matrix.determinant) > 1e-6 else { throw SampleError.invalid }
        inverse = matrix.inverse
        data = try Data(contentsOf: file, options: .alwaysMapped)
        guard data.count == w * h * 16 else { throw SampleError.invalid }
        width = w
        height = h
        sensor = NegativeRaster(
            w: visible[0], h: visible[1], orientation: orientation,
            crop: Region(x: rect[0], y: rect[1], width: w, height: h), path: path)
    }

    func checkSource() throws {
        guard Version(URL(fileURLWithPath: path)) == version else { throw SampleError.changed }
    }

    /// Only on opening the negative editor. A relink to an identical copy should
    /// work. A different scan at the very same path must not inherit a border.
    func sourceDigest() throws -> Data {
        try checkSource()
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1 << 20), !bytes.isEmpty { hash.update(data: bytes) }
        try checkSource()
        return Data(hash.finalize())
    }

    /// The same headroom decode before inversion. Keep it in the helper's
    /// linear ProPhoto space so Compare never asks for another RAW unpack.
    func original(linearProPhoto: CGColorSpace) throws -> CIImage {
        try checkSource()
        return CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
                       format: .RGBAf, colorSpace: sensor == nil ? CGColorSpace(name: CGColorSpace.linearSRGB) : linearProPhoto)
    }

    // The measured border belongs to this one mapped decode. Moving a slider
    // changes the inversion, never the sensor sites. Keep one successful pick,
    // not the pixels, and never hold a lock across a helper process.
    struct BorderMeasurement {
        private let kept = OSAllocatedUnfairLock(initialState: Optional<(box: Region, rgb: RGB)>.none)

        func value(for box: Region, measure: () throws -> RGB) rethrows -> RGB {
            if let hit = kept.withLock({ $0 }), hit.box == box { return hit.rgb }
            let rgb = try measure()
            kept.withLock { $0 = (box, rgb) }
            return rgb
        }
    }
    private let measured = BorderMeasurement()

    private func base(_ r: Region) throws -> RGB {
        guard r.inside(width, height), r.width * r.height <= 65536 else { throw SampleError.invalid }
        try checkSource()
        return try measured.value(for: r) { try measure(r) }
    }

    private func measure(_ r: Region) throws -> RGB {
        if let sensor {
            let region = try sensor.selection(r)
            try checkSource()
            try Self.validateBorder(region.sites, width: region.width, height: region.height)
        }
        // Sample in the same linear channels as the picture being inverted.
        return try data.withUnsafeBytes { bytes in
            let buffer = bytes.bindMemory(to: SIMD4<Float>.self)
            var values = [RGB]()
            for y in r.y..<(r.y + r.height) {
                for x in r.x..<(r.x + r.width) {
                    let p = buffer[y * width + x]
                    let rgb = inverse * RGB(p.x, p.y, p.z)
                    guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite, rgb.min() > 0 else {
                        throw SampleError.invalid
                    }
                    values.append(rgb)
                }
            }
            if sensor == nil {
                // The Bayer test uses four sites. For a scan repeat green,
                // keeping all three measured channels and every border pixel.
                try Self.validateBorder(values.map { Sites($0.x, $0.y, $0.y, $0.z) }, width: r.width, height: r.height)
            }
            var b = RGB.zero
            for c in 0..<3 {
                let sorted = values.map { $0[c] }.sorted()
                b[c] = (sorted[sorted.count / 2] + sorted[(sorted.count - 1) / 2]) / 2
            }
            return b
        }
    }

    @discardableResult
    func validate(_ edit: Adjustment) throws -> RGB {
        guard (0.1...3).contains(edit.gamma), (1...4096).contains(edit.span),
              (0..<3).allSatisfy({ (-4...4).contains(edit.balanceEV[$0]) }) else { throw SampleError.invalid }
        return try base(edit.box)
    }

    /// Step 1 preserves the full oriented camera crop. For a smaller preview
    /// average in positive linear light, including partial rows and columns.
    func positive(_ edit: Adjustment, step: Int = 1) throws -> CIImage {
        guard step > 0, step <= min(width, height) else { throw SampleError.invalid }
        let base = try validate(edit)
        let gain = RGB(exp2(edit.balanceEV.x), exp2(edit.balanceEV.y), exp2(edit.balanceEV.z))
        let w = (width + step - 1) / step
        let h = (height + step - 1) / step
        var output = Data(count: w * h * 16)
        output.withUnsafeMutableBytes { destination in
            nonisolated(unsafe) let rgba = destination.bindMemory(to: SIMD4<Float>.self)
            data.withUnsafeBytes { bytes in
                nonisolated(unsafe) let src = bytes.bindMemory(to: SIMD4<Float>.self)
                // Synchronous like HDRGain.rows. Each worker owns disjoint output
                // rows, reads the same immutable raster and finishes inside both
                // buffer lifetimes. Keep small source rasters serial.
                let chunks = min(h, min(4, ProcessInfo.processInfo.activeProcessorCount), 1 + width * height / 262144)
                DispatchQueue.concurrentPerform(iterations: chunks) { i in
                    let rows = (i * h / chunks)..<((i + 1) * h / chunks)
                    for y in rows {
                        for x in 0..<w {
                            let x0 = x * width / w
                            let x1 = (x + 1) * width / w
                            let y0 = y * height / h
                            let y1 = (y + 1) * height / h
                            var sum = RGB.zero
                            for row in y0..<y1 {
                                for col in x0..<x1 {
                                    let p = src[row * width + col]
                                    let t = (inverse * RGB(p.x, p.y, p.z)) / base
                                    var c = RGB.zero
                                    for k in 0..<3 {
                                        c[k] = (pow(max(t[k], 0.00001), -1 / edit.gamma) - 1) / edit.span
                                    }
                                    sum += simd_clamp(c * gain, RGB.zero, RGB(repeating: 1))
                                }
                            }
                            rgba[y * w + x] = SIMD4(sum / Float((x1 - x0) * (y1 - y0)), 1)
                        }
                    }
                }
            }
        }
        guard let linear = CGColorSpace(name: CGColorSpace.linearSRGB) else { throw SampleError.unsupported }
        return CIImage(
            bitmapData: output, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf,
            colorSpace: linear)
    }
}
