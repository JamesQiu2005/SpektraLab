// Read local Creative Profiles only. The table is the output-referred RGB component,
// never the camera transform, curves, masks or the whole Look. No SDK or profile ships.
// Format reference: Adobe DNG SDK dng_big_table (GetStream, DecodeFromString).
import Foundation
import CryptoKit
import zlib

enum AdobeLook {
    static let limit = 4 << 20

    /// Do not follow aliases outside the two installed folders. The pass is read-only
    /// and includes only Look descriptions, never ordinary presets or DCP files.
    static func installed() -> [URL] {
        let roots = [URL(fileURLWithPath: "/Library"), URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")]
        var files = [URL]()
        for root in roots {
            let directory = root.appendingPathComponent("Application Support/Adobe/CameraRaw/Settings")
            guard let contents = FileManager.default.enumerator(at: directory,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in contents {
                if Task.isCancelled { return [] }
                guard url.pathExtension.lowercased() == "xmp",
                      let attrs = try? attributes(url), attrs["crs:PresetType"] == "Look" else { continue }
                files.append(url)
            }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var descriptionFields: [String: String]?
        private var path: [String] = []
        private var root: Int?
        private var defaultText = ""
        private var reading = false

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attrs: [String: String] = [:]) {
            path.append(elementName)
            if elementName == "rdf:Description", attrs["crs:PresetType"] != nil, descriptionFields == nil {
                descriptionFields = attrs
                root = path.count
            } else if let root, path.count == root + 3,
                      path.suffix(3).elementsEqual(["crs:Group", "rdf:Alt", "rdf:li"]),
                      attrs["xml:lang"] == "x-default" {
                reading = true
                defaultText = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if reading, let root, path.count == root + 3, defaultText.utf8.count < 512 {
                defaultText += string.prefix(81)
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            if let root, path.count == root + 3, reading {
                reading = false
                if descriptionFields?["crs:Group"]?.isEmpty != false {
                    descriptionFields?["crs:Group"] = defaultText
                }
            }
            if path.count == root { root = nil }
            if !path.isEmpty { path.removeLast() }
        }
    }

    private static func attributes(_ url: URL) throws -> [String: String] {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard v.isRegularFile == true, v.isSymbolicLink != true, let count = v.fileSize, count <= limit else {
            throw LUTRefusal.unreadable
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit,
              !bytes.contains(0), bytes.range(of: Data("<!DOCTYPE".utf8)) == nil,
              bytes.range(of: Data("<!ENTITY".utf8)) == nil else { throw LUTRefusal.unreadable }
        let parser = XMLParser(data: bytes)
        let reader = Reader()
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), let attrs = reader.descriptionFields else { throw LUTRefusal.unreadable }
        return attrs
    }

    static func read(_ url: URL) throws -> CubeLUT { try readGrouped(url).table }

    static func readGrouped(_ url: URL) throws -> (table: CubeLUT, group: String?) {
        let attrs = try attributes(url)
        guard attrs["crs:PresetType"] == "Look", let key = attrs["crs:RGBTable"],
              key.count == 32, key.allSatisfy(\.isHexDigit), let field = attrs["crs:Table_" + key]
        else { throw LUTRefusal.noEmbeddedTable }
        guard attrs["crs:SupportsOutputReferred"] == "True",
              attrs["crs:SupportsNormalDynamicRange"] != "False",
              attrs["crs:SupportsColor"] != "False",
              (attrs["crs:CameraModelRestriction"] ?? "").isEmpty else { throw LUTRefusal.sceneLook }
        guard let amount = Float(attrs["crs:RGBTableAmount"] ?? "1"), amount.isFinite, amount > 0, amount <= 2 else {
            throw LUTRefusal.unsupportedLook
        }
        let bytes = try unpack(field)
        // DNG's own content identifier, not an authenticity claim.
        let digest = Insecure.MD5.hash(data: bytes).map { String(format: "%02X", $0) }.joined()
        guard key.uppercased() == digest else { throw LUTRefusal.unreadable }
        let raw = attrs["crs:Group"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (1...80).contains(raw.count) && !raw.contains(where: \.isNewline) ? raw : nil
        return (try decode(bytes, amount: amount), label)
    }

    private static let digits: [UInt8: UInt64] = {
        let alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?\u{60}'|()[]{}@%$#"
        return Dictionary(uniqueKeysWithValues: alphabet.utf8.enumerated().map { ($1, UInt64($0)) })
    }()

    /// Little-endian groups of five base-85 digits. A partial final group contributes
    /// one fewer bytes than digits. Bound the inflate before allocating anything.
    private static func unpack(_ encoded: String) throws -> Data {
        guard encoded.utf8.count < 350_000 else { throw LUTRefusal.unsupportedLook }
        var blob = [UInt8]()
        var sum: UInt64 = 0, multiplier: UInt64 = 1, count = 0
        func flush() throws {
            guard count != 1, sum <= UInt32.max else { throw LUTRefusal.unreadable }
            for i in 0..<max(0, count - 1) { blob.append(UInt8(truncatingIfNeeded: sum >> (8 * i))) }
            sum = 0; multiplier = 1; count = 0
        }
        for byte in encoded.utf8 {
            if byte == 32 || (9...13).contains(byte) { continue }
            guard let d = digits[byte] else { throw LUTRefusal.unreadable }
            sum += multiplier * d
            multiplier *= 85
            count += 1
            if count == 5 { try flush() }
        }
        try flush()
        guard blob.count > 6 else { throw LUTRefusal.unreadable }
        let length = Int(blob.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
        guard (44...196_656).contains(length) else { throw LUTRefusal.unsupportedLook }
        var output = Data(count: length)
        var actual = uLongf(length)
        let rc = output.withUnsafeMutableBytes { dest in
            blob.withUnsafeBufferPointer { src in
                uncompress(dest.bindMemory(to: UInt8.self).baseAddress, &actual,
                           src.baseAddress! + 4, uLong(src.count - 4))
            }
        }
        guard rc == Z_OK, actual == length else { throw LUTRefusal.unreadable }
        return output
    }

    private static func decode(_ bytes: Data, amount: Float) throws -> CubeLUT {
        try bytes.withUnsafeBytes { data in
            func word(_ i: Int) -> UInt32 { data.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian }
            func real(_ i: Int) -> Double { Double(bitPattern: data.loadUnaligned(fromByteOffset: i, as: UInt64.self).littleEndian) }
            let n = Int(word(12))
            guard word(0) == 1, word(4) == 1, word(8) == 3, (2...32).contains(n) else { throw LUTRefusal.unsupportedLook }
            let tail = 16 + 6 * n * n * n
            guard data.count == tail + 28, real(tail + 12) == 0, real(tail + 20).isFinite,
                  real(tail + 20) >= max(Double(amount) - 1e-6, 1) else { throw LUTRefusal.unsupportedLook }
            let mode: LUTEncoding
            switch (word(tail), word(tail + 4), word(tail + 8)) {
            case (1, 3, 0): mode = .lookAdobe
            case (1, 3, 1): mode = .lookAdobeExtended
            case (0, 1, 0): mode = .lookSRGB
            case (0, 1, 1): mode = .lookSRGBExtended
            case (2, 2, 0): mode = .lookProPhoto
            default: throw LUTRefusal.unsupportedLook
            }
            var values = [Float](repeating: 0, count: n * n * n * 3)
            let base = (0..<n).map { UInt16(truncatingIfNeeded: ($0 * 65535 + n / 2) / (n - 1)) }
            for r in 0..<n { for g in 0..<n { for b in 0..<n {
                let source = 16 + 6 * (b + n * (g + n * r))
                let index = 3 * (r + n * (g + n * b))
                for c in 0..<3 {
                    let delta = data.loadUnaligned(fromByteOffset: source + 2 * c, as: UInt16.self).littleEndian
                    values[index + c] = Float(delta &+ base[c == 0 ? r : (c == 1 ? g : b)]) / 65535
                }
            } } }
            return CubeLUT(size: n, values: values, look: mode, amount: amount)
        }
    }
}
