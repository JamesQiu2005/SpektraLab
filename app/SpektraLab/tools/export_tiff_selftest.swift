// Exercise the actual strip writer without relying on this Mac's worker budget.
// Compare every decoded RGB component with the generated image, including row
// ends and the last (incomplete) strip. Compare the tags with serial ImageIO.
import CoreGraphics
import Foundation
import ImageIO

@main
enum TIFFCheck {
    enum Failure: Error { case check(String) }
    static func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure.check(message) }
    }

    static func source(_ w: Int, _ h: Int, space: CFString) -> CGImage {
        // Row padding must never enter the picture.
        let row = w * 4 + 12
        var data = Data(repeating: 0xcd, count: row * h * 2)
        data.withUnsafeMutableBytes { bytes in
            let samples = bytes.bindMemory(to: UInt16.self)
            for y in 0..<h {
                for x in 0..<w {
                    let i = y * row + x * 4
                    samples[i] = UInt16(truncatingIfNeeded: y * 101 + x * 5381)
                    samples[i + 1] = UInt16(truncatingIfNeeded: x * y + x + 311 * y)
                    samples[i + 2] = UInt16(truncatingIfNeeded: (y ^ x) * 12345)
                    samples[i + 3] = .max
                }
            }
        }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: row * 2,
                       space: CGColorSpace(name: space)!, bitmapInfo: info, provider: CGDataProvider(data: data as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func verify(_ image: CGImage, _ file: URL, against serial: URL) throws {
        guard let result = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetCount(result) == 1,
              let read = CGImageSourceCreateImageAtIndex(result, 0, nil),
              let reference = CGImageSourceCreateWithURL(serial as CFURL, nil),
              let expected = CGImageSourceCopyPropertiesAtIndex(reference, 0, nil) as? [CFString: Any],
              let actual = CGImageSourceCopyPropertiesAtIndex(result, 0, nil) as? [CFString: Any] else {
            throw Failure.check("ImageIO could not read the TIFF")
        }
        for key in [kCGImagePropertyPixelHeight, kCGImagePropertyPixelWidth, kCGImagePropertyDepth, kCGImagePropertyProfileName,
                    kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight, kCGImagePropertyTIFFDictionary,
                    kCGImagePropertyExifDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyGPSDictionary] {
            guard let a = actual[key] as? NSObject, let b = expected[key] as? NSObject, a.isEqual(b) else {
                throw Failure.check("TIFF property \(key) differs: \(String(describing: actual[key])) vs \(String(describing: expected[key]))")
            }
        }
        guard read.width == image.width, read.height == image.height, read.bitsPerComponent == 16,
              read.bitsPerPixel == 48 || read.bitsPerPixel == 64,
              let original = image.dataProvider?.data, let decoded = read.dataProvider?.data,
              let src = CFDataGetBytePtr(original), let out = CFDataGetBytePtr(decoded) else {
            throw Failure.check("Incorrect RGB16 geometry")
        }
        let step = read.bitsPerPixel / 8, flip = read.bitmapInfo.contains(.byteOrder16Little) ? 0 : 1
        for y in 0..<read.height {
            for x in 0..<read.width {
                let i = y * image.bytesPerRow + x * 8
                let j = y * read.bytesPerRow + x * step
                for b in 0..<6 where src[i + b] != out[j + (b ^ flip)] {
                    throw Failure.check("Changed component at \(x),\(y), byte \(b)")
                }
            }
        }
    }

    static func run(in dir: URL, w: Int, h: Int, workers: Int, space: CFString) throws {
        let image = source(w, h, space: space)
        let options: [CFString: Any] = [kCGImagePropertyTIFFCompression: 5, kCGImagePropertyTIFFSoftware: "SpektraLab",
                                        kCGImagePropertyTIFFMake: "Test Camera", kCGImagePropertyTIFFOrientation: 1,
                                        kCGImagePropertyTIFFXResolution: 311, kCGImagePropertyTIFFYResolution: 311,
                                        kCGImagePropertyTIFFResolutionUnit: 2]
        var tags: [CFString: Any] = [kCGImagePropertyTIFFDictionary: options, kCGImagePropertyOrientation: 1,
                                     kCGImagePropertyDPIWidth: 311, kCGImagePropertyDPIHeight: 311,
                                     kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.125,
                                                                    kCGImagePropertyExifFNumber: 2.8],
                                     kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "Proof"],
                                     kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 45.0, kCGImagePropertyGPSLatitudeRef: "N",
                                                                    kCGImagePropertyGPSLongitude: 90.0, kCGImagePropertyGPSLongitudeRef: "W"]]
        if workers == 4 {
            // This prompts ImageIO to carry lens information in XMP on macOS.
            tags[kCGImagePropertyExifAuxDictionary] = [kCGImagePropertyExifAuxLensModel: "SL 35mm ƒ/2"]
        }
        let url = dir.appendingPathComponent("strips-\(workers).tif")
        let serial = dir.appendingPathComponent("serial-\(workers).tif")
        let writer = CGImageDestinationCreateWithURL(serial as CFURL, "public.tiff" as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, image, tags as CFDictionary)
        try require(CGImageDestinationFinalize(writer), "Reference encoder failed")
        for n in [0, 1, 9] {
            try require(try !ExportTIFF.write(image, properties: tags, to: url, workers: n), "Invalid worker count")
        }
        try require(try !ExportTIFF.write(image, properties: [:], to: url, workers: workers), "Must require LZW")
        let small = image.cropping(to: CGRect(x: 0, y: 0, width: 600, height: 100))!
        try require(try !ExportTIFF.write(small, properties: tags, to: url, workers: workers), "Small image")
        try require(!FileManager.default.fileExists(atPath: url.path), "Declined write left a file")
        try require(try ExportTIFF.write(image, properties: tags, to: url, workers: workers), "Strip path was not exercised")
        do {
            _ = try ExportTIFF.write(image, properties: tags, to: url, workers: workers)
            throw Failure.check("Replaced an existing partial")
        } catch let error as POSIXError where error.code == .EEXIST {}
        try verify(image, url, against: serial)
        print("TIFF \(w)×\(h) with \(workers) workers passed all \(w * h * 3) RGB16 samples, tags and fallback checks")
    }

    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spk-tiff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try autoreleasepool { try run(in: dir, w: 3001, h: 1471, workers: 4, space: CGColorSpace.rommrgb) }
        try autoreleasepool { try run(in: dir, w: 1500, h: 3000, workers: 2, space: CGColorSpace.displayP3) }
    }
}
