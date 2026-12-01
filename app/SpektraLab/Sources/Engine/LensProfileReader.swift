//  LensProfileReader.swift — a RAW's own lens parameters, read from its TIFF structure, into a `LensProfile`.
//
//  A minimal TIFF walk of our own (IFD0, its chain, SubIFDs, the EXIF IFD): no dependency, and no code read or
//  ported from a GPL program (the owner's rule, 2026-11-13). Tag numbers and layouts are the public TIFF/DNG
//  specifications' and ExifTool's tag tables'; the *meaning* of Sony's numbers was established by measurement
//  (`tools/lens_profile_selftest.swift`, which registers a decode against the camera's own JPEG), and is written
//  down at `sony` with what verified it.
//
//  - **Sony ARW**: the raw SubIFD carries 0x7032 VignettingCorrParams, 0x7035 ChromaticAberrationCorrParams and
//    0x7037 DistortionCorrParams, int16 arrays whose first value is the count of knots that follow (for CA, red's
//    knots then blue's). They are written whatever the camera's own correction settings were (0x7031, 0x7034,
//    0x7036 say what the camera did to its JPEG, not what the lens is).
//  - **DNG**: OpcodeList3's WarpRectilinear and FixVignetteRadial (DNG 1.4 §6, the opcode lists are big-endian
//    whatever the file's order). Measured on this Mac (2026-11-13): Core Image applies OpcodeList1's
//    FixVignetteRadial itself on any DNG (a Ricoh GR II's, its corners doubled with it, halved without), and a
//    DNG's `isLensCorrectionSupported` is OpcodeList3's WarpRectilinear (a Leica Q3's goes false with the tag
//    renamed). So only OpcodeList3 is read, and only for a file Core Image says it cannot correct.

import Foundation

enum LensProfileReader {
    // MARK: the TIFF walk

    /// One IFD's entries: tag → (type, count, the value's bytes' offset in the file).
    struct Entry { var type: Int; var count: Int; var offset: Int }
    struct IFD { var entries: [Int: Entry]; var path: String }

    struct TIFF {
        let data: Data
        let little: Bool
        var ifds: [IFD] = []

        init?(data: Data) {
            guard data.count >= 8 else { return nil }
            self.data = data
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            guard (b0 == 0x49 && b1 == 0x49) || (b0 == 0x4D && b1 == 0x4D) else { return nil }
            little = b0 == 0x49
            // A TIFF's magic is 42; Olympus's ORF and Panasonic's RW2 write their own, and are walked alike.
            var seen = Set<Int>()
            walk(Int(u32(4)), path: "IFD0", chain: true, depth: 0, seen: &seen)
        }

        func u8(_ o: Int) -> UInt8 { o >= 0 && o < data.count ? data[data.startIndex + o] : 0 }
        func u16(_ o: Int) -> UInt16 {
            let a = UInt16(u8(o)), b = UInt16(u8(o + 1))
            return little ? a | b << 8 : a << 8 | b
        }
        func u32(_ o: Int) -> UInt32 {
            let a = UInt32(u16(o)), b = UInt32(u16(o + 2))
            return little ? a | b << 16 : a << 16 | b
        }
        static let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]

        private mutating func walk(_ start: Int, path: String, chain: Bool, depth: Int, seen: inout Set<Int>) {
            var off = start, index = 0
            while off > 0, off + 2 <= data.count, !seen.contains(off), depth < 4, index < 16 {
                seen.insert(off)
                let n = Int(u16(off))
                guard n > 0, n < 4096, off + 2 + 12 * n + 4 <= data.count else { return }
                var entries: [Int: Entry] = [:]
                for i in 0..<n {
                    let o = off + 2 + 12 * i
                    let type = Int(u16(o + 2)), count = Int(u32(o + 4))
                    let size = (Self.sizes[type] ?? 1) * count
                    entries[Int(u16(o))] = Entry(type: type, count: count, offset: size <= 4 ? o + 8 : Int(u32(o + 8)))
                }
                let name = index == 0 ? path : "\(path)+\(index)"
                ifds.append(IFD(entries: entries, path: name))
                for (tag, label) in [(0x14A, "sub"), (0x8769, "exif")] {
                    guard let e = entries[tag] else { continue }
                    for k in 0..<min(e.count, 8) {
                        walk(Int(u32(e.offset + 4 * k)), path: "\(name).\(label)\(k)", chain: false, depth: depth + 1, seen: &seen)
                    }
                }
                guard chain else { return }
                off = Int(u32(off + 2 + 12 * n))
                index += 1
            }
        }

        func int16s(_ e: Entry) -> [Int] {
            guard e.type == 8 || e.type == 3 else { return [] }
            return (0..<min(e.count, 256)).map { e.type == 8 ? Int(Int16(bitPattern: u16(e.offset + 2 * $0))) : Int(u16(e.offset + 2 * $0)) }
        }
        func uint(_ e: Entry) -> Int? {
            switch e.type { case 3: Int(u16(e.offset)); case 4, 13: Int(u32(e.offset)); default: nil }
        }
        func bytes(_ e: Entry) -> Data? {
            let size = (Self.sizes[e.type] ?? 1) * e.count
            guard e.offset >= 0, e.offset + size <= data.count else { return nil }
            return data.subdata(in: data.startIndex + e.offset ..< data.startIndex + e.offset + size)
        }
        func string(_ e: Entry) -> String? {
            bytes(e).flatMap { String(data: $0, encoding: .ascii) }?.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: "\0")))
        }
        /// Single floats (type 11), as many as the entry holds (at most 64).
        func floats(_ e: Entry) -> [Double] {
            guard e.type == 11 else { return [] }
            return (0..<min(e.count, 64)).map { Double(Float(bitPattern: u32(e.offset + 4 * $0))) }
        }
        /// The entries of an IFD that is not on the file's own chain (a MakerNote's), whose values past four bytes sit at
        /// `base` + their offset.
        func entries(at off: Int, base: Int) -> [Int: Entry] {
            guard off > 0, off + 2 <= data.count else { return [:] }
            let n = Int(u16(off))
            guard n > 0, n < 4096, off + 2 + 12 * n <= data.count else { return [:] }
            var out: [Int: Entry] = [:]
            for i in 0..<n {
                let o = off + 2 + 12 * i
                let type = Int(u16(o + 2)), count = Int(u32(o + 4))
                let size = (Self.sizes[type] ?? 1) * count
                out[Int(u16(o))] = Entry(type: type, count: count, offset: size <= 4 ? o + 8 : base + Int(u32(o + 8)))
            }
            return out
        }
        func first(_ tag: Int) -> (IFD, Entry)? {
            for ifd in ifds { if let e = ifd.entries[tag] { return (ifd, e) } }
            return nil
        }
        var make: String? { first(0x10F).flatMap { string($0.1) } }

        /// The largest JPEG picture the file carries (JPEGInterchangeFormat 0x201/0x202, or a strip of compression 6/7
        /// that is not the raw data itself — a compressed ARW's and a DNG's raw are lossless JPEG, photometric CFA or
        /// linear raw): its bytes' range. A Sony ARW's camera preview, which the self-test registers against.
        var largestJPEG: Range<Int>? {
            var best: Range<Int>?
            func take(_ start: Int, _ length: Int) {
                guard length > 1024, start > 0, start + length <= data.count, u8(start) == 0xFF, u8(start + 1) == 0xD8 else { return }
                if best == nil || length > best!.count { best = start ..< start + length }
            }
            for ifd in ifds {
                if let s = ifd.entries[0x201].flatMap(uint), let l = ifd.entries[0x202].flatMap(uint) { take(s, l) }
                let photometric = ifd.entries[0x106].flatMap(uint) ?? 0
                if let c = ifd.entries[0x103].flatMap(uint), c == 6 || c == 7, photometric != 32803, photometric != 34892,
                   let s = ifd.entries[0x111].flatMap(uint), let l = ifd.entries[0x117].flatMap(uint) { take(s, l) }
            }
            return best
        }
    }

    static func tiff(_ url: URL) -> TIFF? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return TIFF(data: data)
    }

    // MARK: what a file says

    /// The profile `url` carries that the app can apply, or nil: a Sony ARW's parameters, else a DNG's OpcodeList3,
    /// else — for LibRaw's decode only (`libRaw`) — an Olympus or OM System ORF's. Whether Core Image corrects the file
    /// itself is not asked here (`LensCorrection` asks it). An ORF's own is LibRaw's alone: Core Image corrects every
    /// ORF that carries it (TG-6, TG-7, E-M10 Mark IV, OM-1 measured 2026-11-20), so under Apple's decoder these
    /// files are corrected exactly as before.
    static func profile(_ url: URL, libRaw: Bool = false) -> LensProfile? {
        guard let tiff = tiff(url) else { return nil }
        return sony(tiff) ?? dngOpcodes(tiff) ?? (libRaw ? olympus(tiff) : nil)
    }

    // MARK: Sony

    /// A Sony ARW's knots as written: each array without its leading count.
    struct SonyKnots: Equatable, Sendable {
        var distortion: [Int]?
        var vignetting: [Int]?
        var red: [Int]?
        var blue: [Int]?
        /// What the camera did to its own JPEG (0x7031, 0x7034, 0x7036), for the self-test's table.
        var vignettingSetting: Int?, caSetting: Int?, distortionSetting: Int?
    }

    static func sonyKnots(_ tiff: TIFF) -> SonyKnots? {
        guard tiff.make?.uppercased().hasPrefix("SONY") == true else { return nil }
        guard let ifd = tiff.ifds.first(where: { $0.entries[0x7037] != nil || $0.entries[0x7032] != nil || $0.entries[0x7035] != nil })
        else { return nil }
        func knots(_ tag: Int) -> [Int]? {
            guard let e = ifd.entries[tag] else { return nil }
            let v = tiff.int16s(e)
            guard let n = v.first, n >= 2, v.count >= n + 1 else { return nil }
            return Array(v[1...n])
        }
        var k = SonyKnots(distortion: knots(0x7037), vignetting: knots(0x7032))
        if let ca = knots(0x7035), ca.count % 2 == 0, ca.count >= 4 {
            k.red = Array(ca[0..<(ca.count / 2)]); k.blue = Array(ca[(ca.count / 2)...])
        }
        k.vignettingSetting = ifd.entries[0x7031].flatMap(tiff.uint)
        k.caSetting = ifd.entries[0x7034].flatMap(tiff.uint)
        k.distortionSetting = ifd.entries[0x7036].flatMap(tiff.uint)
        return k
    }

    /// Sony's knots as a profile. **The model, and what it rests on** (2026-11-13, `tools/lens_profile_selftest.swift`):
    ///
    /// - **distortion** `D = 1 + v·2⁻¹⁴`, the source radius over the corrected one, knot `i` of `n` at radius
    ///   `i / (n − 1)` of the half-diagonal. *Not* verifiable against the camera's JPEG on the samples: every one
    ///   was shot with distortion compensation off (0x7036 = 0), and its JPEG registers to Core Image's uncorrected
    ///   decode within 0.01–0.09 % of the half-diagonal (0.4–0.8 px), the corrected one further off. Verified instead
    ///   against Adobe's own measured profile of the same lens (Camera Raw's LCP), by registering the app's corrected
    ///   decode to the decode corrected by Adobe's model, a scale and shift removed: FE 24-70mm F2.8 GM II at 51 mm,
    ///   0.045 % of the half-diagonal at worst (uncorrected 0.54 %), FE 35mm F1.8 0.021–0.023 % (uncorrected 0.05 %).
    ///   As curves: the opposite sign is 1.3–2.2 % off Adobe's; knots at `(i + ½) / (n − 1)` are also inside 0.1 %,
    ///   but `i / (n − 1)` fits the knots as an even polynomial of the radius (a lens's distortion is one) better on
    ///   both lenses, and puts the first knot (≈ 0) at the centre. The Sigma 85mm F1.4 Art has no Adobe profile here.
    /// - **chromatic aberration** (0x7035): *not applied*. Core Image's decode of these files shows no red–green or
    ///   blue–green shift (0.00 px median over ~130 patches a ring, A7 III with FE 35mm F1.8 and A7 V with GM II),
    ///   where Sony's knots read as `1 + v·2⁻²¹` predict up to 1.2 px; applying them made a 1.25 px fringe that was
    ///   not there (`includeCA` keeps the reading for the self-test).
    /// - **vignetting** (0x7032): *not applied*. Core Image ignores Sony's tags (a copy with them zeroed decodes to the
    ///   same bits), and the camera's own preview JPEG measures within ±0.1 stop of that uncorrected decode at every
    ///   radius although 0x7031 says Auto: no oracle here verifies the law to a few percent (`sonyVignettingVerified`).
    ///
    /// `radius` overrides where knot `i` of `n` sits, for the self-test's comparison of hypotheses.
    static func sonyProfile(_ k: SonyKnots, radius: ((Int, Int) -> Double)? = nil, includeCA: Bool = false,
                            vignettingStops: Double = 0.5, includeVignetting: Bool = sonyVignettingVerified) -> LensProfile? {
        let at = radius ?? { i, n in Double(i) / Double(n - 1) }
        func radial(_ v: [Int]?, _ f: (Int) -> Double) -> LensProfile.Radial? {
            guard let v, v.count >= 2, v.contains(where: { $0 != 0 }) else { return nil }
            return .init(radii: v.indices.map { at($0, v.count) }, values: v.map(f))
        }
        var p = LensProfile(source: .sonyEmbedded)
        p.distortion = radial(k.distortion) { 1 + Double($0) / 16384 }
        if includeCA {
            p.redScale = radial(k.red) { 1 + Double($0) / 2_097_152 }
            p.blueScale = radial(k.blue) { 1 + Double($0) / 2_097_152 }
        }
        if includeVignetting { p.vignetting = radial(k.vignetting) { pow(2, vignettingStops * Double($0) / 8192) } }
        return p.corrects ? p : nil
    }

    /// Whether Sony's vignetting law was verified to a few percent. Until it is, the gain is left off: a wrong gain is
    /// worse than none.
    static let sonyVignettingVerified = false

    static func sony(_ tiff: TIFF) -> LensProfile? { sonyKnots(tiff).flatMap { sonyProfile($0) } }


    // MARK: Olympus / OM System

    /// An Olympus or OM System ORF's own correction parameters, as written: the MakerNote's ImageProcessing IFD
    /// (0x2040) 0x150A, four floats (k2, k4, k6, scale), and 0x150C, six (red's three, then blue's); CameraSettings
    /// (0x2020) 0x0300 MacroMode; Equipment (0x2010) 0x0203 LensModel, empty on a fixed-lens body.
    struct OlympusParameters: Equatable, Sendable {
        var distortion: [Double]?
        var aberration: [Double]?
        /// 0x1510, which most bodies write equal to 0x150A (TG-6, TG-7, OM-1) and some do not (an E-M10 Mark IV with the
        /// 14-42 EZ): kept for the self-test's table, never applied (`olympus` says which verified).
        var distortionAlternate: [Double]?
        var macroMode: Int?
        var lens: String?
        /// ImageProcessing 0x0614, 0x0615: the whole picture's width and height, which the coefficients are over; and
        /// 0x1113, the frame the camera keeps of it (left, top, right, bottom, inclusive) — a 3:2 or 16:9 picture is a
        /// band of the 4:3 sensor's (a TG-6 at 3:2: 0, 164, 3999, 2835 of 4000 × 3000), and Core Image's and LibRaw's
        /// frame is that band.
        var whole: (width: Int, height: Int)?
        var crop: [Int]?

        static func == (a: Self, b: Self) -> Bool {
            a.distortion == b.distortion && a.aberration == b.aberration && a.distortionAlternate == b.distortionAlternate
                && a.macroMode == b.macroMode && a.lens == b.lens && a.crop == b.crop
                && a.whole?.width == b.whole?.width && a.whole?.height == b.whole?.height
        }
    }

    /// The MakerNote's three IFDs the reader needs. Its layout (ExifTool's Olympus tag tables, as facts): a header —
    /// "OLYMPUS\0" + byte order + version (12 bytes), or "OM SYSTEM\0\0\0" + byte order + version (16), offsets from
    /// the MakerNote's start; or the old "OLYMP\0" + version (8), offsets from the file's — then an IFD whose 0x2010,
    /// 0x2020 and 0x2040 are sub-IFDs (type 13, or 4 / 7 on older bodies), at an offset on the same base.
    static func olympusParameters(_ tiff: TIFF) -> OlympusParameters? {
        guard let make = tiff.make?.uppercased(), make.hasPrefix("OLYMPUS") || make.hasPrefix("OM DIGITAL") || make.hasPrefix("OM SYSTEM"),
              let (_, note) = tiff.first(0x927C), note.count > 16 else { return nil }
        let start = note.offset
        let head = (0..<12).map { tiff.u8(start + $0) }
        let first: Int, base: Int
        if head.starts(with: Array("OM SYSTEM".utf8)) { first = start + 16; base = start }
        else if head.starts(with: Array("OLYMPUS".utf8) + [0]) { first = start + 12; base = start }
        else if head.starts(with: Array("OLYMP".utf8) + [0]) { first = start + 8; base = 0 }
        else { return nil }
        let main = tiff.entries(at: first, base: base)
        func sub(_ tag: Int) -> [Int: Entry] {
            guard let e = main[tag], [4, 7, 13].contains(e.type) else { return [:] }
            let at = e.type == 7 ? e.offset : base + Int(tiff.u32(e.offset))
            return tiff.entries(at: at, base: base)
        }
        let processing = sub(0x2040), settings = sub(0x2020), equipment = sub(0x2010)
        func floats(_ tag: Int, _ n: Int) -> [Double]? {
            guard let e = processing[tag], e.type == 11, e.count == n else { return nil }
            let v = tiff.floats(e)
            return v.count == n && v.allSatisfy(\.isFinite) ? v : nil
        }
        var p = OlympusParameters(distortion: floats(0x150A, 4), aberration: floats(0x150C, 6),
                                  distortionAlternate: floats(0x1510, 4))
        p.macroMode = settings[0x0300].flatMap(tiff.uint)
        p.lens = equipment[0x0203].flatMap(tiff.string)
        if let w = processing[0x0614].flatMap(tiff.uint), let h = processing[0x0615].flatMap(tiff.uint), w > 0, h > 0 { p.whole = (w, h) }
        if let e = processing[0x1113], e.type == 3, e.count == 4 {
            let v = tiff.int16s(e)
            if v.count == 4, v[2] > v[0], v[3] > v[1] { p.crop = v }
        }
        guard p.distortion != nil || p.aberration != nil else { return nil }
        return p
    }

    /// The parameters as a profile. **The model, and what it rests on** (2026-11-20, `tools/lens_profile_selftest.swift`'s
    /// Olympus case, which registers against Core Image's own correction of the same file):
    ///
    /// - **distortion** (0x150A): `D = scale · (1 + k2 r² + k4 r⁴ + k6 r⁶)`, the source radius over the corrected one,
    ///   r over the half-diagonal of Core Image's frame, centred. An OM System TG-7 at 4.5 mm, LibRaw's decode with this
    ///   applied against Core Image's corrected decode at 3000 px wide, a scale and shift removed: 0.19 px (0.010 % of
    ///   the half-diagonal) at worst out to r 0.95, where uncorrected is off by 12 px at r 0.55 and cannot be matched
    ///   beyond it. The same polynomial at 0.8 or 1.25 of that radius, or taken as the corrected radius over the
    ///   source's, is 4–18 px off.
    /// - **Microscope mode** (CameraSettings 0x0300 = 2): *not corrected* — no sample in that mode was available to
    ///   verify that the coefficients the camera writes there read the same way, and a wrong warp is worse than none.
    ///   Verified the same way on a TG-6 at 3:2 (0.26 px, 0.014 %), an E-M10 Mark IV with the 14-42 EZ at 16:9 (0.27 px,
    ///   0.016 %; its 0x1510, which differs there, is 10.7 px off and is not read) and an OM-1 with the 7-14 F2.8
    ///   (0.24 px, 0.013 %, its scale 0.988): every Olympus and OM body that writes the tag, interchangeable lenses
    ///   among them, is read alike. On a 3:2 or 16:9 frame r is over the whole 4:3 picture's half-diagonal (0x0614,
    ///   0x0615) from its centre, the frame being 0x1113's band of it: the TG-6 is 7 px off without that.
    static func olympusProfile(_ p: OlympusParameters, includeCA: Bool = olympusCAVerified) -> LensProfile? {
        guard p.macroMode != 2 else { return nil }
        var out = LensProfile(source: .olympusEmbedded)
        // The frame's radius over the whole picture's: the coefficients' r is over the whole 4:3 picture's half-diagonal,
        // from its centre; the frame is the camera's crop of it (a TG-6 at 3:2: 0.962; measured, 7 px off at 3:2 without it).
        var s = 1.0
        if let whole = p.whole, let c = p.crop {
            let w = Double(whole.width), h = Double(whole.height)
            let cx = w / 2 - Double(c[0]), cy = h / 2 - Double(c[1])
            let fw = Double(c[2] - c[0] + 1), fh = Double(c[3] - c[1] + 1)
            let norm = [(0.0, 0.0), (fw, 0), (0, fh), (fw, fh)].map { hypot(cx - $0.0, cy - $0.1) }.max() ?? 1
            s = norm / (0.5 * hypot(w, h))
            out.centre = CGPoint(x: cx / fw, y: cy / fh)
        }
        if let k = p.distortion, k.count == 4, k[3] > 0.5, k[3] < 1.5, k[0...2].contains(where: { $0 != 0 }) {
            out.distortion = .sampled { r in let q = (s * r) * (s * r); return k[3] * (1 + q * (k[0] + q * (k[1] + q * k[2]))) }
        }
        if includeCA, let c = p.aberration, c.count == 6, c.contains(where: { $0 != 0 }) {
            out.redScale = olympusAberration(Array(c[0..<3]), s)
            out.blueScale = olympusAberration(Array(c[3..<6]), s)
        }
        return out.corrects ? out : nil
    }

    /// Whether 0x150C's reading (`olympusAberration`) verified: no (`LensCorrection.appliesChromaticAberration` has the
    /// measurement). The reading is kept for the self-test's table.
    static let olympusCAVerified = false

    /// One channel's three CA numbers as its source radius over green's.
    static func olympusAberration(_ c: [Double], _ s: Double = 1) -> LensProfile.Radial {
        .sampled { r in let q = (s * r) * (s * r); return 1 + c[0] + q * (c[1] + q * c[2]) }
    }

    static func olympus(_ tiff: TIFF) -> LensProfile? { olympusParameters(tiff).flatMap { olympusProfile($0) } }

    // MARK: DNG opcodes

    struct WarpRectilinear: Equatable, Sendable {
        /// Per plane (one for all, or red, green, blue): kr0…kr3, kt0, kt1.
        var planes: [[Double]]
        var cx: Double, cy: Double
    }
    struct FixVignetteRadial: Equatable, Sendable {
        var k: [Double]   // k0…k4
        var cx: Double, cy: Double
    }

    /// An opcode list's two radial opcodes (DNG 1.4 §6.2: WarpRectilinear is 1, FixVignetteRadial 3), big-endian.
    static func opcodes(_ list: Data) -> (warp: WarpRectilinear?, vignette: FixVignetteRadial?) {
        let b = [UInt8](list)
        func u32(_ o: Int) -> Int { o + 4 <= b.count ? Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3]) : 0 }
        func f64(_ o: Int) -> Double {
            guard o + 8 <= b.count else { return .nan }
            var bits: UInt64 = 0
            for i in 0..<8 { bits = bits << 8 | UInt64(b[o + i]) }
            return Double(bitPattern: bits)
        }
        var warp: WarpRectilinear?, vignette: FixVignetteRadial?
        let count = u32(0)
        var o = 4
        for _ in 0..<min(count, 64) {
            let id = u32(o), size = u32(o + 12), p = o + 16
            guard p + size <= b.count else { break }
            if id == 1, size >= 4 {
                let n = u32(p)
                if (n == 1 || n == 3), size >= 4 + 48 * n + 16 {
                    let planes = (0..<n).map { i in (0..<6).map { f64(p + 4 + 48 * i + 8 * $0) } }
                    warp = WarpRectilinear(planes: planes, cx: f64(p + 4 + 48 * n), cy: f64(p + 12 + 48 * n))
                }
            } else if id == 3, size >= 56 {
                vignette = FixVignetteRadial(k: (0..<5).map { f64(p + 8 * $0) }, cx: f64(p + 40), cy: f64(p + 48))
            }
            o = p + size
        }
        return (warp, vignette)
    }

    /// The opcodes as a profile. WarpRectilinear: source radius over corrected radius
    /// `kr0 + kr1 r² + kr2 r⁴ + kr3 r⁶` (tangential terms are not part of a radial model and are dropped; none of
    /// the samples has any), green's plane the distortion and red's and blue's over it the aberration.
    /// FixVignetteRadial: gain `1 + k0 r² + k1 r⁴ + k2 r⁶ + k3 r⁸ + k4 r¹⁰`. Both centred at (cx, cy) of the image,
    /// r over the distance from it to the farthest corner, as `LensProfile` measures.
    static func profile(warp: WarpRectilinear?, vignette: FixVignetteRadial?) -> LensProfile? {
        var p = LensProfile(source: .dngOpcodes)
        func poly(_ k: [Double]) -> (Double) -> Double { { r in let r2 = r * r; return k[0] + r2 * (k[1] + r2 * (k[2] + r2 * k[3])) } }
        if let warp, warp.planes.allSatisfy({ $0.count == 6 && $0.allSatisfy(\.isFinite) }), warp.cx.isFinite, warp.cy.isFinite {
            let green = warp.planes.count == 3 ? warp.planes[1] : warp.planes[0]
            p.distortion = .sampled(poly(green))
            if warp.planes.count == 3 {
                let g = poly(green), r = poly(warp.planes[0]), b = poly(warp.planes[2])
                let red = LensProfile.Radial.sampled { r($0) / g($0) }, blue = LensProfile.Radial.sampled { b($0) / g($0) }
                if red.values.contains(where: { abs($0 - 1) > 1e-7 }) { p.redScale = red }
                if blue.values.contains(where: { abs($0 - 1) > 1e-7 }) { p.blueScale = blue }
            }
            p.centre = CGPoint(x: warp.cx, y: warp.cy)
        }
        if let vignette, vignette.k.allSatisfy(\.isFinite), vignette.cx.isFinite, vignette.cy.isFinite {
            let k = vignette.k
            p.vignetting = .sampled { r in let r2 = r * r; return 1 + r2 * (k[0] + r2 * (k[1] + r2 * (k[2] + r2 * (k[3] + r2 * k[4])))) }
            if p.distortion == nil { p.centre = CGPoint(x: vignette.cx, y: vignette.cy) }
        }
        return p.corrects ? p : nil
    }

    static func dngOpcodes(_ tiff: TIFF) -> LensProfile? {
        guard tiff.ifds.first?.entries[0xC612] != nil else { return nil }   // DNGVersion
        // The raw IFD's (NewSubfileType 0, or IFD0 where it is the raw one); OpcodeList3 only (see the head).
        let raw = tiff.ifds.first { ($0.entries[0xFE].flatMap(tiff.uint) ?? 0) == 0 && $0.entries[0xC74E] != nil }
        guard let e = raw?.entries[0xC74E], let list = tiff.bytes(e) else { return nil }
        let o = opcodes(list)
        return profile(warp: o.warp, vignette: o.vignette)
    }
}
