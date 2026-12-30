//  CubeLUT.swift — a 3D LUT as the app keeps it: a `.cube` file read as hostile input, the table normalised, and the
//  managed copy's own file (DESIGN 2.5.0 §7, RFC edit-presets-and-luts "Architecture", the owner's D6).
//
//  **Reading a `.cube`** (`CubeParser.parse`) checks before it allocates and refuses with the design's words:
//
//  - the file's size first, before a byte is read (`maxFileBytes`, 40 MB: a 65³ table in text is 8–11 MB);
//  - a byte-order mark, Windows and old-Mac line endings, `#` comments (whole lines and the end of a row), `TITLE`
//    and keywords this reader does not use are tolerated; a NUL byte, or bytes that are not UTF-8, are a binary file:
//    **Not a 3D LUT**;
//  - a 3D table only: `LUT_1D_SIZE`, `LUT_1D_INPUT_RANGE` (a 1D table, or a 1D shaper in front of a 3D one, which this
//    pass cannot apply) and a file with no `LUT_3D_SIZE` before its first row are **Not a 3D LUT**;
//  - the size is checked when it is read, before the table is reserved: 2 to 65 (**Larger than 65 × 65 × 65**);
//  - exactly N³ rows of exactly three numbers: fewer is **The table is incomplete: 35,000 of 35,937 rows**, more is
//    refused as more, a row of two or four numbers names its row;
//  - every value finite (**Contains a value that is not a number**: `nan`, `inf`, a word where a number goes);
//  - `DOMAIN_MIN` / `DOMAIN_MAX` (and Resolve's `LUT_3D_INPUT_RANGE`) honoured: a lookup maps the domain onto the
//    table, and a domain whose maximum is not above its minimum on every channel is refused.
//
//  **The normalised table** (`CubeLUT`): size, domain, and N³ RGB rows as float32, red fastest (the `.cube` order),
//  `-0` written as `0`. Its **identity is its content** (`id`: the first 128 bits of SHA-256 over the normalised bytes,
//  hex), so one table imported twice under two names, or with other comments, other line endings or other digits
//  that round to the same float, is one asset. The managed copy is this normalised form (`spklut`), never the
//  person's file: the original is not read again after the import.
//
//  **The `.spklut` file**: `SPKLUT01`, the size (u32), a spare u32, the domain (6 × f32), the rows (N³ × 3 × f32),
//  all little-endian. Read back, its hash must be its name's (`CubeLUT.read(_:expecting:)`): a damaged copy is a
//  missing asset, never a picture drawn through a table that is not the one named.
//
//  No UIKit, no Metal: `tools/lut_selftest.swift` compiles this.

import CryptoKit
import Foundation

/// What a LUT's table expects its input to be, declared when it is imported (D6: never inferred from a file's name).
/// The pass converts Layer 2's values (Display P3, the sRGB curve) to this, looks up, and converts back.
enum LUTEncoding: String, CaseIterable, Codable, Sendable, Identifiable {
    /// sRGB primaries, the sRGB curve: what most photo editors' LUTs expect. Preselected.
    case srgb = "srgb"
    /// Display P3 primaries, the sRGB curve: Layer 2's own values, no conversion.
    case displayP3 = "displayP3"
    /// Rec. 709 primaries (sRGB's), display-referred with BT.1886's 2.4 power: a video grade's.
    case rec709 = "rec709"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .srgb: "sRGB"
        case .displayP3: "Display P3"
        case .rec709: "Rec. 709"
        case .lookAdobe: "Adobe RGB (2.2)"
        case .lookAdobeExtended: "Adobe RGB (2.2+)"
        case .lookSRGB: "sRGB"
        case .lookSRGBExtended: "sRGB+"
        case .lookProPhoto: "ProPhoto RGB (1.8)"
        }
    }

    /// The import's preselection (DESIGN §7).
    static let `default` = LUTEncoding.srgb
    // Look modes also determine interpolation, gamut handling and mixing. They cannot
    // be assigned to a .cube or changed in the library after import.
    case lookAdobe = "lookAdobe", lookAdobeExtended = "lookAdobeExtended", lookSRGB = "lookSRGB"
    case lookSRGBExtended = "lookSRGBExtended", lookProPhoto = "lookProPhoto"
    static let cubeChoices: [Self] = [.srgb, .displayP3, .rec709]
    var isLook: Bool { !Self.cubeChoices.contains(self) }
    var lookCode: UInt32 {
        switch self {
        case .lookAdobe: 1
        case .lookAdobeExtended: 2
        case .lookSRGB: 3
        case .lookSRGBExtended: 4
        case .lookProPhoto: 5
        default: 0
        }
    }
}

/// Why a `.cube` file was not taken: the design's sentences, one each (DESIGN 2.5.0 §7).
enum LUTRefusal: Error, Equatable, Sendable {
    case notThreeD
    case incomplete(rows: Int, of: Int)
    case tooManyRows(rows: Int, of: Int)
    case notANumber
    case tooLarge
    case tooSmall
    case badRow(Int)
    case emptyDomain
    case fileTooLarge(bytes: Int64)
    case unreadable, differentTable, notSaved, noEmbeddedTable, unsupportedLook, sceneLook
    /// The same table is in the library already, under this name.
    case duplicate(name: String)

    var line: String {
        switch self {
        case .notThreeD: L("Not a 3D LUT")
        case .incomplete(let rows, let of): L("The table is incomplete: \(Fmt.thousands(rows)) of \(Fmt.thousands(of)) rows")
        case .tooManyRows(let rows, let of): L("The table has more rows than its size: \(Fmt.thousands(rows)) for \(Fmt.thousands(of))")
        case .notANumber: L("Contains a value that is not a number")
        case .tooLarge: L("Larger than 65 × 65 × 65")
        case .tooSmall: L("Smaller than 2 × 2 × 2")
        case .badRow(let row): L("Row \(Fmt.thousands(row)) does not hold three numbers")
        case .emptyDomain: L("The table's domain is empty")
        case .fileTooLarge: L("The file is too large to be a LUT")
        case .sceneLook: L("This Look requires a different input or camera.")
        case .noEmbeddedTable: L("No embedded RGB table")
        case .unsupportedLook: L("Unsupported RGB table format, colour space or amount")
        case .differentTable: L("The table differs from the missing LUT.")
        case .notSaved: L("The LUT could not be saved")
        case .unreadable: L("The file could not be read")
        case .duplicate(let name): L("Already imported as “\(name)”")
        }
    }
}

/// A 3D table, normalised: what the store keeps and the pass uploads.
struct CubeLUT: Equatable, Sendable {
    /// N: the table is N × N × N.
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// N³ rows of R, G, B, red fastest: `values[3 * (r + N * (g + N * b)) + c]`.
    let values: [Float]
    let look: LUTEncoding?
    let amount: Float

    static let sizes: ClosedRange<Int> = 2...65

    /// The table's identity: the first 128 bits of SHA-256 over its normalised bytes, as 32 hex digits.
    var id: String { Self.hash(of: normalisedBytes) }
    /// A 65³ table is 3.3 MB as floats.
    var bytes: Int { values.count * 4 }
    var sizeText: String { "\(size) × \(size) × \(size)" }

    init(size: Int, domainMin: SIMD3<Float> = .zero, domainMax: SIMD3<Float> = .one, values: [Float], look: LUTEncoding? = nil, amount: Float = 1) {
        self.look = look; self.amount = amount
        self.size = size
        self.domainMin = domainMin
        self.domainMax = domainMax
        // −0 is 0: two files that print zero two ways are one table.
        self.values = values.map { $0 == 0 ? 0 : $0 }
    }

    /// The identity table at `size` over the unit domain: entry (r, g, b) is (r, g, b) / (N − 1).
    static func identity(size: Int) -> CubeLUT { made(size: size) { $0 } }

    /// A table of `f` sampled at its grid over the unit domain (a check's known transforms).
    static func made(size n: Int, _ f: (SIMD3<Float>) -> SIMD3<Float>) -> CubeLUT {
        var v = [Float](); v.reserveCapacity(n * n * n * 3)
        let top = Float(n - 1)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            let o = f(SIMD3<Float>(Float(r) / top, Float(g) / top, Float(b) / top))
            v.append(o.x); v.append(o.y); v.append(o.z)
        } } }
        return CubeLUT(size: n, values: v)
    }

    // MARK: the managed copy

    static let magic = Array("SPKLUT01".utf8)
    static let lookMagic = Array("SPKLUT02".utf8)

    /// The `.spklut` bytes: the header, then the rows (little-endian).
    var normalisedBytes: Data {
        var d = Data(capacity: 8 + 8 + 24 + values.count * 4)
        d.append(contentsOf: look == nil ? Self.magic : Self.lookMagic)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func f32(_ v: Float) { u32(v.bitPattern) }
        u32(UInt32(size)); u32(look?.lookCode ?? 0)
        for c in 0..<3 { f32(domainMin[c]) }
        for c in 0..<3 { f32(domainMax[c]) }
        if look != nil { f32(amount) }
        values.withUnsafeBufferPointer { p in
            #if _endian(little)
            d.append(UnsafeBufferPointer(start: UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: UInt8.self), count: p.count * 4))
            #else
            for v in p { f32(v) }
            #endif
        }
        return d
    }

    static func hash(of data: Data) -> String {
        SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Bound reads before allocation, including a managed file replaced after the library opened.
    static func copyBytes(at url: URL) -> Data? {
        let side = sizes.upperBound
        let limit = 44 + side * side * side * 12
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
              (40...limit).contains(size), let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count == size else { return nil }
        return data
    }

    /// The Metal pass multiplies by a precomputed scale. Finite endpoints can still
    /// yield infinity in that division, and multiplying a boundary zero by it yields NaN.
    static func usableDomain(_ low: SIMD3<Float>, _ high: SIMD3<Float>, size: Int) -> Bool {
        (0..<3).allSatisfy { c in
            let span = high[c] - low[c]
            return span > 0 && span.isFinite && (Float(size - 1) / span).isFinite
        }
    }

    /// A managed copy read back; nil if it is not one, or (with `expecting`) not the table of that id.
    static func read(_ data: Data, expecting id: String? = nil) -> CubeLUT? {
        let lookFile = data.starts(with: lookMagic)
        guard data.count >= 40, lookFile || data.starts(with: magic) else { return nil }
        func u32(_ at: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
        }
        let n = Int(u32(8))
        let offset = lookFile ? 44 : 40
        guard sizes.contains(n), data.count == offset + n * n * n * 12 else { return nil }
        let mode = lookFile ? LUTEncoding.allCases.first { $0.isLook && $0.lookCode == u32(12) } : nil
        let amount = lookFile ? Float(bitPattern: u32(40)) : 1
        guard (!lookFile || mode != nil), amount.isFinite, amount > 0, amount <= 2 else { return nil }
        if let id, hash(of: data) != id { return nil }
        let dmin = SIMD3<Float>(Float(bitPattern: u32(16)), Float(bitPattern: u32(20)), Float(bitPattern: u32(24)))
        let dmax = SIMD3<Float>(Float(bitPattern: u32(28)), Float(bitPattern: u32(32)), Float(bitPattern: u32(36)))
        let count = n * n * n * 3
        var values = [Float](repeating: 0, count: count)
        values.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { src in out.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[offset..<(offset + count * 4)])) }
        }
        #if !_endian(little)
        values = values.map { Float(bitPattern: UInt32(littleEndian: $0.bitPattern)) }
        #endif
        guard values.allSatisfy(\.isFinite), usableDomain(dmin, dmax, size: n) else { return nil }
        return CubeLUT(size: n, domainMin: dmin, domainMax: dmax, values: values, look: mode, amount: amount)
    }

    /// The table at `x` (in its own domain), trilinear, clamped to the domain: the pass's lookup on the CPU, for a
    /// check that holds the GPU's to it.
    func lookup(_ x: SIMD3<Float>, tetrahedral: Bool = false) -> SIMD3<Float> {
        let n = size, top = Float(n - 1)
        var p = SIMD3<Float>(repeating: 0)
        for c in 0..<3 {
            let k = min(max(x[c], domainMin[c]), domainMax[c])
            p[c] = min(max((k - domainMin[c]) / (domainMax[c] - domainMin[c]) * top, 0), top)
        }
        let i0 = SIMD3<Int>(Int(min(p.x.rounded(.down), top - 1)), Int(min(p.y.rounded(.down), top - 1)), Int(min(p.z.rounded(.down), top - 1)))
        let f = p - SIMD3<Float>(Float(i0.x), Float(i0.y), Float(i0.z))
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> {
            let i = 3 * (r + n * (g + n * b))
            return SIMD3<Float>(values[i], values[i + 1], values[i + 2])
        }
        if tetrahedral {
            let order = [0, 1, 2].sorted { f[$0] > f[$1] }
            var index = i0
            var output = at(index.x, index.y, index.z) * (1 - f[order[0]])
            for i in 0..<3 {
                index[order[i]] += 1
                let weight = f[order[i]] - (i < 2 ? f[order[i + 1]] : 0)
                output += at(index.x, index.y, index.z) * weight
            }
            return output
        }
        func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
        let x00 = mix(at(i0.x, i0.y, i0.z), at(i0.x + 1, i0.y, i0.z), f.x)
        let x10 = mix(at(i0.x, i0.y + 1, i0.z), at(i0.x + 1, i0.y + 1, i0.z), f.x)
        let x01 = mix(at(i0.x, i0.y, i0.z + 1), at(i0.x + 1, i0.y, i0.z + 1), f.x)
        let x11 = mix(at(i0.x, i0.y + 1, i0.z + 1), at(i0.x + 1, i0.y + 1, i0.z + 1), f.x)
        return mix(mix(x00, x10, f.y), mix(x01, x11, f.y), f.z)
    }
}

/// The `.cube` reader (the header's rules). Pure and synchronous: callers run it off the main actor.
enum CubeParser {
    /// Past this a file is not read at all: a 65³ table in text is 8–11 MB.
    static let maxFileBytes: Int64 = 40 << 20

    /// The file at `url`: its size checked before it is read.
    static func parse(contentsOf url: URL) throws -> CubeLUT {
        let size: Int64
        do {
            let v = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard v.isRegularFile == true else { throw LUTRefusal.unreadable }
            size = Int64(v.fileSize ?? 0)
        } catch let r as LUTRefusal { throw r } catch { throw LUTRefusal.unreadable }
        guard size <= maxFileBytes else { throw LUTRefusal.fileTooLarge(bytes: size) }
        guard let file = try? FileHandle(forReadingFrom: url) else { throw LUTRefusal.unreadable }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: Int(maxFileBytes) + 1) else { throw LUTRefusal.unreadable }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> CubeLUT {
        guard Int64(data.count) <= maxFileBytes else { throw LUTRefusal.fileTooLarge(bytes: Int64(data.count)) }
        // A NUL is a binary file; so are bytes that are not UTF-8 (a title or a comment may be any language's).
        let bytes = [UInt8](data)
        if bytes.contains(0) { throw LUTRefusal.notThreeD }
        guard String(bytes: bytes, encoding: .utf8) != nil else { throw LUTRefusal.notThreeD }
        var start = 0
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { start = 3 }
        return try bytes.withUnsafeBufferPointer { buf in try parse(buf, from: start, count: buf.count) }
    }

    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0B || c == 0x0C }
    private static func isLetter(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F }

    private static func parse(_ b: UnsafeBufferPointer<UInt8>, from: Int, count n: Int) throws -> CubeLUT {
        var size = 0
        var expected = 0
        var values: [Float] = []
        var rows = 0
        var dmin = SIMD3<Float>(0, 0, 0), dmax = SIMD3<Float>(1, 1, 1)
        var i = from

        /// Up to `want` + 1 numbers from `at` within the line `[at, end)`; a token that is no number is refused. Each
        /// token is read by Swift's own `Double(_:)` (the C locale's, whatever the process's: "0,5" is no number), and
        /// one of up to 15 bytes is made with no allocation.
        func numbers(_ at: Int, _ end: Int, _ want: Int) throws -> [Double] {
            var out: [Double] = []
            var p = at
            while true {
                while p < end, isSpace(b[p]) { p += 1 }
                if p >= end { break }
                var e = p
                while e < end, !isSpace(b[e]) { e += 1 }
                guard e - p <= 64, let v = Double(String(decoding: UnsafeBufferPointer(rebasing: b[p..<e]), as: UTF8.self)) else {
                    throw LUTRefusal.notANumber
                }
                out.append(v)
                p = e
                if out.count > want { break }
            }
            return out
        }

        while i < n {
            var end = i
            while end < n, b[end] != 0x0A, b[end] != 0x0D { end += 1 }
            let next = end < n ? (b[end] == 0x0D && end + 1 < n && b[end + 1] == 0x0A ? end + 2 : end + 1) : end
            defer { i = next }
            // A comment to the end of the line.
            var stop = i
            while stop < end, b[stop] != 0x23 { stop += 1 }
            var s = i
            while s < stop, isSpace(b[s]) { s += 1 }
            guard s < stop else { continue }
            if isLetter(b[s]) {
                var e = s
                while e < stop, !isSpace(b[e]) { e += 1 }
                let word = String(decoding: UnsafeBufferPointer(rebasing: b[s..<e]), as: UTF8.self)
                switch word {
                case "TITLE": continue
                case "LUT_1D_SIZE", "LUT_1D_INPUT_RANGE": throw LUTRefusal.notThreeD
                case "LUT_3D_SIZE":
                    let v = try numbers(e, stop, 1)
                    guard size == 0, rows == 0, v.count == 1, v[0] == v[0].rounded() else {
                        throw LUTRefusal.notThreeD
                    }
                    // Checked before a byte of the table is reserved.
                    guard v[0] >= Double(CubeLUT.sizes.lowerBound) else { throw LUTRefusal.tooSmall }
                    guard v[0] <= Double(CubeLUT.sizes.upperBound) else { throw LUTRefusal.tooLarge }
                    size = Int(v[0])
                    expected = size * size * size
                    values.reserveCapacity(expected * 3)
                case "DOMAIN_MIN", "DOMAIN_MAX":
                    let v = try numbers(e, stop, 3)
                    guard rows == 0, v.count == 3 else { throw LUTRefusal.notThreeD }
                    // Finite as the Float the pass reads, not only as a Double: `1e39` is a Float's infinity, and a domain
                    // to infinity made every pixel the table's first entry (or NaN, with both ends infinite).
                    guard v.allSatisfy({ $0.isFinite && Float($0).isFinite }) else { throw LUTRefusal.notANumber }
                    let d = SIMD3<Float>(Float(v[0]), Float(v[1]), Float(v[2]))
                    if word == "DOMAIN_MIN" { dmin = d } else { dmax = d }
                case "LUT_3D_INPUT_RANGE":
                    let v = try numbers(e, stop, 2)
                    guard rows == 0, v.count == 2 else { throw LUTRefusal.notThreeD }
                    guard v.allSatisfy({ $0.isFinite && Float($0).isFinite }) else { throw LUTRefusal.notANumber }
                    dmin = SIMD3<Float>(repeating: Float(v[0])); dmax = SIMD3<Float>(repeating: Float(v[1]))
                case "nan", "NaN", "NAN", "inf", "Inf", "INF", "infinity", "Infinity":
                    // A word that strtod reads as a number: a row whose first value is not finite.
                    guard size > 0 else { throw LUTRefusal.notThreeD }
                    throw LUTRefusal.notANumber
                default:
                    // A keyword this reader does not use (LUT_IN_VIDEO_RANGE, a vendor's own): tolerated before the
                    // table; after a row, a word where a number goes.
                    if rows > 0 { throw LUTRefusal.notANumber }
                    continue
                }
                continue
            }
            // A row: exactly three finite numbers, after the size.
            guard size > 0 else { throw LUTRefusal.notThreeD }
            let v = try numbers(s, stop, 3)
            guard v.count == 3 else { throw LUTRefusal.badRow(rows + 1) }
            guard v.allSatisfy(\.isFinite), v.allSatisfy({ Float($0).isFinite }) else { throw LUTRefusal.notANumber }
            rows += 1
            guard rows <= expected else {
                // Count the rest without keeping them, to say how many there are.
                var extra = rows
                var j = next
                while j < n {
                    var e = j
                    while e < n, b[e] != 0x0A, b[e] != 0x0D { e += 1 }
                    var t = j
                    while t < e, isSpace(b[t]) { t += 1 }
                    if t < e, b[t] != 0x23, !isLetter(b[t]) { extra += 1 }
                    j = e < n ? (b[e] == 0x0D && e + 1 < n && b[e + 1] == 0x0A ? e + 2 : e + 1) : e
                }
                throw LUTRefusal.tooManyRows(rows: extra, of: expected)
            }
            values.append(Float(v[0])); values.append(Float(v[1])); values.append(Float(v[2]))
        }
        guard size > 0 else { throw LUTRefusal.notThreeD }
        #if LUT_BROKEN_count
        // `tools/lut_selftest.swift`'s mutant: the rows not counted (a short table padded with zeros).
        while values.count < expected * 3 { values.append(0) }
        #else
        guard rows == expected else { throw LUTRefusal.incomplete(rows: rows, of: expected) }
        #endif
        guard (0..<3).allSatisfy({ dmax[$0] > dmin[$0] }) else { throw LUTRefusal.emptyDomain }
        // A span a Float cannot hold (-3e38 to 3e38) is a scale of 0: every pixel the first entry.
        guard CubeLUT.usableDomain(dmin, dmax, size: size) else { throw LUTRefusal.notANumber }
        return CubeLUT(size: size, domainMin: dmin, domainMax: dmax, values: values)
    }

    /// A table as `.cube` text (a check's files, and Export LUT should one ever be offered).
    static func text(_ lut: CubeLUT, title: String? = nil, newline: String = "\n") -> String {
        var s = ""
        if let title { s += "TITLE \"\(title)\"" + newline }
        s += "LUT_3D_SIZE \(lut.size)" + newline
        if lut.domainMin != .zero || lut.domainMax != .one {
            s += "DOMAIN_MIN \(lut.domainMin.x) \(lut.domainMin.y) \(lut.domainMin.z)" + newline
            s += "DOMAIN_MAX \(lut.domainMax.x) \(lut.domainMax.y) \(lut.domainMax.z)" + newline
        }
        var i = 0
        while i < lut.values.count {
            s += "\(lut.values[i]) \(lut.values[i + 1]) \(lut.values[i + 2])" + newline
            i += 3
        }
        return s
    }
}
