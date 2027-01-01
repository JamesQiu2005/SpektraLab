// ImageIO still compresses every pixel and writes the colour profile and camera metadata.
// Large, ordinary 16-bit RGB TIFFs consist of independent LZW strips. Produce several
// strips per worker, keep the first TIFF's directories, and point the strip tables at
// the combined payloads. Unknown layouts use the standard single-image encoder.
import CoreGraphics
import Darwin
import Foundation
import ImageIO

enum ExportTIFF {
    private enum Layout: Error { case unsupported }
    private struct Band {
        let data: Data
        let strips: [Range<Int>]
        let rows: Int
        let directory: [Int: Int]
        let exif: [Int: Int]
        let xmp: Data?

        // Accept only the classic big-endian layout ImageIO generates for our own
        // RGB16 images. Never parse a source file or an existing TIFF from disk.
        init(_ encoded: Data, width: Int, height: Int) throws {
            func read(_ i: Int, _ length: Int) throws -> Int {
                guard i >= 0, i + length <= encoded.count else { throw Layout.unsupported }
                var value = 0
                for k in i..<(i + length) { value = (value << 8) | Int(encoded[k]) }
                return value
            }
            func tags(_ offset: Int) throws -> [Int: Int] {
                let n = try read(offset, 2)
                guard offset >= 8, n > 0, n < 512, try read(offset + 2 + 12 * n, 4) == 0 else { throw Layout.unsupported }
                var locations: [Int: Int] = [:]
                for index in 0..<n {
                    let entry = offset + 2 + index * 12
                    guard locations.updateValue(entry, forKey: try read(entry, 2)) == nil else { throw Layout.unsupported }
                }
                return locations
            }
            guard try read(0, 4) == 0x4d4d002a else { throw Layout.unsupported }
            let primary = try tags(read(4, 4))
            func value(_ tag: Int, _ entries: [Int: Int], or fallback: Int? = nil) throws -> Int {
                guard let entry = entries[tag] else {
                    if let fallback { return fallback }
                    throw Layout.unsupported
                }
                let type = try read(entry + 2, 2)
                guard (type == 3 || type == 4), try read(entry + 4, 4) == 1 else { throw Layout.unsupported }
                return try read(entry + 8, type == 3 ? 2 : 4)
            }
            let lines = try value(278, primary)
            guard lines > 0, try value(256, primary) == width, try value(257, primary) == height,
                  try value(259, primary) == 5, try value(262, primary) == 2, try value(277, primary) == 3,
                  try value(274, primary, or: 1) == 1, try value(284, primary, or: 1) == 1,
                  try value(317, primary, or: 1) == 1, primary[322] == nil, primary[330] == nil,
                  primary[338] == nil, let bits = primary[258],
                  try read(bits + 2, 2) == 3, try read(bits + 4, 4) == 3 else { throw Layout.unsupported }
            let bitsAt = try read(bits + 8, 4)
            for ch in 0..<3 where try read(bitsAt + ch * 2, 2) != 16 { throw Layout.unsupported }
            let count = (height + lines - 1) / lines
            func table(_ tag: Int) throws -> Int {
                guard let entry = primary[tag], try read(entry + 2, 2) == 4,
                      try read(entry + 4, 4) == count else { throw Layout.unsupported }
                return count == 1 ? entry + 8 : try read(entry + 8, 4)
            }
            let offsets = try table(273), sizes = try table(279)
            var ranges: [Range<Int>] = []
            for index in 0..<count {
                let offset = try read(offsets + index * 4, 4), size = try read(sizes + index * 4, 4)
                guard offset >= 8, size > 0, offset + size <= encoded.count else { throw Layout.unsupported }
                ranges.append(offset..<(offset + size))
            }
            let exif = primary[34665] == nil ? [:] : try tags(value(34665, primary))
            if exif[40963] != nil {
                guard try value(40963, exif) == height else { throw Layout.unsupported }
            }
            // ImageIO may put lens and caption information into an XMP packet.
            // Read just this bounded BYTE field, without interpreting its XML.
            if let field = primary[700] {
                let n = try read(field + 4, 4), start = try read(field + 8, 4)
                guard try read(field + 2, 2) == 1, (5...1_048_576).contains(n),
                      start >= 8, start + n <= encoded.count else { throw Layout.unsupported }
                self.xmp = encoded.subdata(in: start..<(start + n))
            } else {
                self.xmp = nil
            }
            self.data = encoded
            self.strips = ranges
            self.directory = primary
            self.exif = exif
            self.rows = lines
        }
    }

    private static func encode(_ source: CGImage, range: Range<Int>, properties: [CFString: Any]) throws -> Band {
        try autoreleasepool {
            let rect = CGRect(x: 0, y: range.lowerBound, width: source.width, height: range.count)
            // ImageIO appends compressed bytes in small pieces. Reserve room
            // for a noisy RGB16 band so the allocator needn't retain each
            // intermediate capacity. Metadata can still grow the first band.
            guard let buffer = NSMutableData(capacity: source.width * range.count * 10 + 4096) else {
                throw Layout.unsupported
            }
            guard let image = source.cropping(to: rect),
                  let destination = CGImageDestinationCreateWithData(buffer, "public.tiff" as CFString, 1, nil) else {
                throw Layout.unsupported
            }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw Layout.unsupported }
            return try Band(buffer as Data, width: source.width, height: range.count)
        }
    }

    private final class Slot: @unchecked Sendable {
        // A distinct slot per iteration, consumed after concurrentPerform joins.
        var band: Band?
    }

    /// False requests a serial retry. Surface actual I/O failures to the caller.
    static func write(_ image: CGImage, properties: [CFString: Any], to url: URL,
                      workers: Int) throws -> Bool {
        let w = image.width, h = image.height
        guard workers >= 2, workers <= 8, w <= 65535, h <= 65535, w >= 512,
              w * h >= 4_000_000, w * h <= 250_000_000,
              image.bitsPerComponent == 16, image.bitsPerPixel == 64,
              image.alphaInfo == .noneSkipLast, image.colorSpace?.model == .rgb,
              image.bitmapInfo.contains(.byteOrder16Little), image.decode == nil,
              !image.bitmapInfo.contains(.floatComponents),
              let settings = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
              (settings[kCGImagePropertyTIFFCompression] as? NSNumber)?.intValue == 5 else { return false }
        // Aim for about 1 MiB of uncompressed RGB per worker at typical
        // camera widths. Always keep complete strips at interior boundaries.
        let strip = max(1, 131072 / (w * 6))
        let bandRows = strip * max(4, min(8, h / (workers * 2 * strip)))
        guard h > 2 * bandRows else { return false }
        var created = false
        do {
            let first = try encode(image, range: 0..<bandRows, properties: properties)
            guard bandRows % first.rows == 0, first.strips.count > 1 else { return false }
            // Preserve the packet verbatim only if a different band height
            // and origin produce exactly the same bytes. A dimension-dependent
            // packet must be written by ImageIO for the whole frame.
            if let packet = first.xmp {
                let sample = try encode(image, range: bandRows..<(bandRows + first.rows), properties: properties)
                guard sample.xmp == packet else { return false }
            }
            // The writer publishes its private file only after reading it back. Use
            // one exclusive descriptor for the data and the final table updates.
            let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
            }
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            created = true
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: first.data)
            var length = first.data.count
            var strips = first.strips
            // Bound live memory to one wave. Only the first band's metadata is kept.
            for y in stride(from: bandRows, to: h, by: bandRows * workers) {
                try Task.checkCancellation()
                let starts = Array(stride(from: y, to: min(y + bandRows * workers, h), by: bandRows))
                let slots = starts.map { _ in Slot() }
                DispatchQueue.concurrentPerform(iterations: slots.count) { i in
                    let start = starts[i]
                    slots[i].band = try? encode(image, range: start..<min(h, start + bandRows),
                        properties: [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]])
                }
                for slot in slots {
                    guard let part = slot.band, part.rows == first.rows else { throw Layout.unsupported }
                    // Adjacent payloads can use one write without carrying any
                    // directories or padding from the temporary band.
                    var pending: Range<Int>?
                    for range in part.strips {
                        if let run = pending, run.upperBound == range.lowerBound {
                            pending = run.lowerBound..<range.upperBound
                        } else {
                            if let run = pending { try handle.write(contentsOf: part.data[run]) }
                            pending = range
                        }
                        strips.append(length..<(length + range.count))
                        length += range.count
                    }
                    if let run = pending { try handle.write(contentsOf: part.data[run]) }
                }
            }
            guard strips.count == (h + first.rows - 1) / first.rows, length + strips.count * 8 + 4 <= UInt32.max else {
                throw Layout.unsupported
            }
            if length % 2 != 0 {
                try handle.write(contentsOf: [UInt8(0)])
                length += 1
            }
            func word(_ value: Int) -> [UInt8] {
                withUnsafeBytes(of: UInt32(value).bigEndian) { Array($0) }
            }
            try handle.write(contentsOf: strips.flatMap { word($0.lowerBound) })
            try handle.write(contentsOf: strips.flatMap { word($0.count) })
            func overwrite(_ offset: Int, _ bytes: [UInt8]) throws {
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: bytes)
            }
            // ImageLength and the optional Exif PixelYDimension belong to the whole image.
            for entry in [first.directory[257], first.exif[40963]].compactMap({ $0 }) {
                let short = first.data[entry + 3] == 3
                try overwrite(entry + 8, word(short ? h << 16 : h))
            }
            // StripOffsets and StripByteCounts point to the two new LONG arrays.
            for (tag, start) in [(273, length), (279, length + strips.count * 4)] {
                guard let entry = first.directory[tag] else { throw Layout.unsupported }
                try overwrite(entry + 4, word(strips.count) + word(start))
            }
            try handle.close()
            return true
        } catch Layout.unsupported {
            if created { try FileManager.default.removeItem(at: url) }
            return false
        }
    }
}
