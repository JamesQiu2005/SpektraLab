// PrinterProof.swift — an SDR soft proof for a tagged preview. Never used by the export writer.
import ColorSync
import CoreGraphics
import Foundation

enum PrinterProof {
    enum Intent: String, CaseIterable, Sendable {
        case relative, perceptual
    }

    enum Failure: Error {
        case invalidProfile, notPrinter, missingTransform, unsupportedImage, conversion
    }

    static let maximumProfileBytes = 32 * 1024 * 1024

    /// Accept output profiles with a forward and a reverse transform. ColorSync alone
    /// can also open monitor profiles, which are not printer/paper descriptions.
    private static func printer(_ data: Data, intent: Intent) throws -> ColorSyncProfile {
        guard (132...maximumProfileBytes).contains(data.count) else { throw Failure.invalidProfile }
        let tags = try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Set<UInt32> in
            func word(_ offset: Int) -> UInt32 {
                UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            let count = Int(word(128))
            guard Int(word(0)) == bytes.count, word(36) == 0x61637370, // acsp
                  count > 0, count <= (bytes.count - 132) / 12 else { throw Failure.invalidProfile }
            guard word(12) == 0x70727472, // prtr
                  word(16) == 0x434D594B || word(16) == 0x52474220 else { throw Failure.notPrinter }
            var tags = Set<UInt32>()
            for i in 0..<count {
                let base = 132 + 12 * i
                let start = Int(word(base + 4)), length = Int(word(base + 8))
                guard start >= 132 + count * 12, start % 4 == 0, length >= 8,
                      start <= bytes.count - length, tags.insert(word(base)).inserted else {
                    throw Failure.invalidProfile
                }
            }
            return tags
        }
        // PCS → printer for the requested intent, printer → PCS for relative colourimetry.
        guard tags.contains(intent == .relative ? 0x42324131 : 0x42324130), // B2A1 / B2A0
              tags.contains(0x41324231) else { throw Failure.missingTransform } // A2B1
        guard let profile = ColorSyncProfileCreate(data as CFData, nil)?.takeRetainedValue(),
              ColorSyncProfileVerify(profile, nil, nil) else { throw Failure.invalidProfile }
        return profile
    }

    static func render(_ image: CGImage, profile data: Data, intent: Intent) throws -> CGImage {
        let printer = try printer(data, intent: intent)
        guard let space = image.colorSpace, space.model == .rgb,
              let icc = space.copyICCData(),
              let rgb = ColorSyncProfileCreate(icc, nil)?.takeRetainedValue() else {
            throw Failure.unsupportedImage
        }
        let relative = kColorSyncRenderingIntentRelative.takeUnretainedValue()
        let intoPrinter = intent == .perceptual ? kColorSyncRenderingIntentPerceptual.takeUnretainedValue() : relative
        let input = kColorSyncTransformDeviceToPCS.takeUnretainedValue()
        let output = kColorSyncTransformPCSToDevice.takeUnretainedValue()
        func entry(_ profile: ColorSyncProfile, _ direction: CFString, _ rendering: CFString) -> [String: Any] {
            [kColorSyncProfile.takeUnretainedValue() as String: profile,
             kColorSyncRenderingIntent.takeUnretainedValue() as String: rendering,
             kColorSyncTransformTag.takeUnretainedValue() as String: direction]
        }
        let chain = [entry(rgb, input, relative), entry(printer, output, intoPrinter),
                     entry(printer, input, relative), entry(rgb, output, relative)]
        guard let transform = ColorSyncTransformCreate(chain as CFArray, nil)?.takeRetainedValue() else {
            throw Failure.conversion
        }
        let w = image.width, h = image.height, stride = w * 8
        let flags = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        func bitmap() -> CGContext? {
            CGContext(data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: stride,
                      space: space, bitmapInfo: flags)
        }
        guard let src = bitmap(), let dst = bitmap(), let from = src.data, let to = dst.data else {
            throw Failure.unsupportedImage
        }
        src.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let layout = ColorSyncDataLayout(kColorSyncAlphaPremultipliedLast.rawValue)
        defer { withExtendedLifetime(src) {} }
        guard ColorSyncTransformConvert(transform, w, h, to, kColorSync16BitInteger, layout, stride,
                                        from, kColorSync16BitInteger, layout, stride, nil),
              let result = dst.makeImage() else { throw Failure.conversion }
        return result
    }
}
