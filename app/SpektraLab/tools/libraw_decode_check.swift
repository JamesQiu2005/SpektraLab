// libraw_decode_check.swift — Settings' RAW decoder (2.4.2) through the app's own decode (`RawExposure.prepare`), over
// a folder of RAW files (`curated_RAW_test/`: the repository's four, and whatever anyone drops in), with the helper the app
// bundles (`vendor/libraw/macos/spkraw-host`, named by SPEKTRALAB_RAW_HOST).
//
// The bars, as checked numbers:
// - the keys: Apple's decode keys are 2.4.1's byte for byte (no decoder word); LibRaw's add `|decoder=libraw.1` to
//   `pixelsKey` and `exposureKey` (the develop stamp's), so one decoder's picture is never kept under the other's;
// - every file LibRaw reads is decoded by LibRaw (its facts say `libraw …`), at the size asked, with the frame's shape
//   and orientation: aspect within 2 % of Apple's, and the two decodes' log-luminance at 64 px correlated above
//   `correlationBar` (a picture upside down or turned correlates far below it);
// - LibRaw's exposure is Core Image's, roughly: its midtones within ±`exposureBar` (0.5 EV) of Apple's (`midtoneEV`), the
//   file's baseline exposure applied by both (another decoder, not another exposure);
// - a custom white balance moves LibRaw's picture (warmer at 7500 K than at 3500 K: R/B rises), and the neutral pick
//   (`NeutralPick.decodeBalance`) returns a white balance in range, in one decode;
// - a RAW's size with LibRaw chosen, for a file Apple cannot size (public PR #161): within 4 px of Core Image's frame for
//   every sample (what the decode is cut to), the decode's own for a sample whose camera model is renamed so that Apple
//   reads no size, and asked of a header, not a decode: every file in under `sizeBar`;
// - with no helper (SPEKTRALAB_RAW_HOST naming nothing), no file is decoded, and the failure says the helper is missing
//   (2.5.0: until then it was Apple's decode under LibRaw's keys, docs/rfc/2026-11-22-libraw-export-preview.md).
// A file neither decoder reads is a failure; a file only Apple reads is listed, not failed (LibRaw's camera table), with
// LibRaw's refusal, unless the refusal is of the file itself (truncated, damaged: Apple's decoder draws what is there): under LibRaw it is a failure the app says, never Apple's picture.
//
//   tools/libraw_decode_check.sh [samples folder]
//   LIBRAW_CHECK_BREAK_ORIENTATION=1 tools/libraw_decode_check.sh   # LibRaw's picture turned over: every row must fail
//   LIBRAW_CHECK_BREAK_EXPOSURE=1 tools/libraw_decode_check.sh      # LibRaw's picture a stop up: every row must fail

import CoreImage
import Foundation
import ImageIO
import Metal
import simd
import SwiftUI

extension Color { init(hexString: String) { self = .gray } }

@main
struct LibRawDecodeCheck {
    static let correlationBar = 0.80
    /// LibRaw's midtones against Core Image's, in EV: the same exposure, give or take the decoders' own.
    static let exposureBar = 0.5
    /// The longest `LibRawDecode.size` may take, in seconds: the helper's `probe` (an open, nothing unpacked) is a few
    /// milliseconds and a process; a 45 MP decode is 1.3 s.
    static let sizeBar = 0.3
    static let edge = 64
    static let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                             .cacheIntermediates: false])

    /// `image` as `edge`-long-edge linear ProPhoto luminance, top row first.
    static func luminance(_ image: CIImage) -> (w: Int, h: Int, y: [Double])? {
        let small = RawExposure.scaled(image, toLongEdge: edge)
        let e = small.extent.integral
        let w = Int(e.width), h = Int(e.height)
        guard w > 0, h > 0 else { return nil }
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: LibRawDecode.linearProPhoto)
        var y = [Double](repeating: 0, count: w * h)
        for i in 0..<(w * h) { y[i] = 0.2880 * Double(px[4 * i]) + 0.7119 * Double(px[4 * i + 1]) + 0.0001 * Double(px[4 * i + 2]) }
        return (w, h, y)
    }

    static func rgbMean(_ image: CIImage) -> SIMD3<Double> {
        let small = RawExposure.scaled(image, toLongEdge: edge)
        let e = small.extent.integral
        let w = Int(e.width), h = Int(e.height)
        var px = [Float](repeating: 0, count: w * h * 4)
        context.render(small, toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: LibRawDecode.linearProPhoto)
        var s = SIMD3<Double>(0, 0, 0)
        for i in 0..<(w * h) { s += SIMD3(Double(px[4 * i]), Double(px[4 * i + 1]), Double(px[4 * i + 2])) }
        return s / Double(w * h)
    }

    /// How much brighter `b` is than `a`, in EV: the median over the picture's midtones (`a`'s 20th to 60th percentile). The
    /// means' ratio alone was the measure until 2026-12-22, and each has a picture it misreads: Apple's decoder rebuilds
    /// clipped highlights and LibRaw does not, so a bright sky moves the mean (0.6 EV, healthy files of three cameras);
    /// Apple takes too much black off a DC-S1M2's file (`RawBlack`), which moves a dark frame's midtones (0.54 EV).
    static func midtoneEV(_ a: (w: Int, h: Int, y: [Double]), _ b: (w: Int, h: Int, y: [Double])) -> Double {
        let sorted = a.y.sorted()
        let lo = sorted[sorted.count / 5], hi = sorted[sorted.count * 3 / 5]
        var evs: [Double] = []
        for r in 0..<a.h { for c in 0..<a.w {
            let v = a.y[r * a.w + c]
            guard v >= lo, v <= hi, v > 1e-6 else { continue }
            let w = b.y[min(b.h - 1, r * b.h / a.h) * b.w + min(b.w - 1, c * b.w / a.w)]
            evs.append(log2(max(w, 1e-7) / v))
        } }
        evs.sort()
        return evs.isEmpty ? 0 : evs[evs.count / 2]
    }

    /// Pearson correlation of log luminance, `b` resampled to `a`'s grid by nearest neighbour.
    static func correlation(_ a: (w: Int, h: Int, y: [Double]), _ b: (w: Int, h: Int, y: [Double])) -> Double {
        var xs = [Double](), ys = [Double]()
        for r in 0..<a.h { for c in 0..<a.w {
            let br = min(b.h - 1, r * b.h / a.h), bc = min(b.w - 1, c * b.w / a.w)
            xs.append(log(max(a.y[r * a.w + c], 1e-5))); ys.append(log(max(b.y[br * b.w + bc], 1e-5)))
        } }
        let n = Double(xs.count), mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<xs.count { sxy += (xs[i] - mx) * (ys[i] - my); sxx += (xs[i] - mx) * (xs[i] - mx); syy += (ys[i] - my) * (ys[i] - my) }
        return sxy / max(sqrt(sxx * syy), 1e-12)
    }

    /// This process's footprint (what jetsam counts), in GB.
    /// A copy of `url` beside this binary with its camera's model renamed (its last letter changed wherever the header's
    /// TIFF Model is written): a camera neither decoder has heard of, which LibRaw opens by its maker's format and Apple
    /// does not. Nil where the file names no model.
    static func renamedModel(_ url: URL) -> URL? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let model = (props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel] as? String,
              let old = model.trimmingCharacters(in: .whitespaces).data(using: .ascii), old.count > 1,
              var data = try? Data(contentsOf: url) else { return nil }
        var new = old
        new[new.count - 1] = old.last == UInt8(ascii: "9") ? UInt8(ascii: "8") : UInt8(ascii: "9")
        var from = data.startIndex
        while let r = data.range(of: old, in: from..<data.endIndex) { data.replaceSubrange(r, with: new); from = r.upperBound }
        let copy = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("renamed-model." + url.pathExtension)
        return (try? data.write(to: copy)) == nil ? nil : copy
    }

    static func footprintGB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1e9 : -1
    }

    /// Two different camera frames of the same format, smaller file first. Only the scratch copy changes.
    static func checkFrameRewrite(_ first: URL, _ second: URL) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let photo = folder.appendingPathComponent("Revision").appendingPathExtension(first.pathExtension)
        let replacement = try Data(contentsOf: second)
        var original = try Data(contentsOf: first)
        guard first.pathExtension.lowercased() == second.pathExtension.lowercased(),
              original.count <= replacement.count, let expected = LibRawDecode.appleFrame(second) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        original.count = replacement.count
        try original.write(to: photo, options: .withoutOverwriting)
        var info = stat()
        guard stat(photo.path, &info) == 0, let before = LibRawDecode.appleFrame(photo), before != expected else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Write through the open file. Truncating it can change the file number on exFAT.
        let handle = try FileHandle(forWritingTo: photo)
        do {
            defer { try? handle.close() }
            try handle.write(contentsOf: replacement)
            try handle.synchronize()
        }
        let times = [info.st_atimespec, info.st_mtimespec]
        var after = stat()
        guard utimensat(AT_FDCWD, photo.path, times, 0) == 0, stat(photo.path, &after) == 0,
              after.st_ino == info.st_ino, after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              let current = LibRawDecode.appleFrame(photo) else { throw CocoaError(.fileReadUnknown) }
        print("RAW frame before \(before), expected \(expected), read \(current)")
        guard current == expected else { throw CocoaError(.fileReadCorruptFile) }
        try fm.removeItem(at: photo)
        guard let offline = LibRawDecode.appleFrame(photo), offline == expected else {
            throw CocoaError(.fileReadUnknown)
        }
    }

    // No photograph required. Four Bayer positions must agree across the
    // border, even where a repeating pattern vanishes in the block averages.
    static func checkBorder() throws {
        let good = SIMD4<Float>(0.62, 0.51, 0.35, 0.51)
        let flat = [SIMD4<Float>](repeating: good, count: 81 * 21)
        try RawNegative.validateBorder(flat, width: 81, height: 21)
        var clipped = flat
        clipped[clipped.count - 1].w = 1
        do {
            try RawNegative.validateBorder(clipped, width: 81, height: 21)
            throw RawNegative.SampleError.invalid
        } catch RawNegative.SampleError.clipped {}
        let stripes = (0..<1600).map { good * ($0.isMultiple(of: 2) ? Float(0.8) : Float(1.2)) }
        do {
            try RawNegative.validateBorder(stripes, width: 80, height: 20)
            throw RawNegative.SampleError.invalid
        } catch RawNegative.SampleError.uneven {}
        // Same region on another frame must not share a reading. A failed
        // measurement must be retried, without evicting the last good pick.
        let first = RawNegative.BorderMeasurement(), second = RawNegative.BorderMeasurement()
        let a = RawNegative.Region(x: 12, y: 8, width: 80, height: 40)
        let b = RawNegative.Region(x: 14, y: 8, width: 80, height: 40)
        var calls = 0
        func read() -> RawNegative.RGB {
            calls += 1
            return SIMD3(repeating: Float(calls))
        }
        let original = first.value(for: a, measure: read)
        do {
            _ = try first.value(for: b) { throw RawNegative.SampleError.clipped }
            throw RawNegative.SampleError.invalid
        } catch RawNegative.SampleError.clipped {}
        guard first.value(for: a, measure: read) == original,
              second.value(for: a, measure: read) != original,
              first.value(for: b, measure: read) != original,
              first.value(for: a, measure: read) != original, calls == 4 else {
            throw RawNegative.SampleError.invalid
        }
        print("negative border reuse: frame, selection, rejection and retry passed")
        print("negative border: odd sizes, clipped last site and periodic texture passed")
    }

    // Explicit fixtures only: a known border in the oriented camera crop.
    // No edits or generated files beside the photograph.
    static func checkNegative(_ args: [String]) async throws {
        guard args.count == 7, let x = Int(args[3]), let y = Int(args[4]),
              let w = Int(args[5]), let h = Int(args[6]) else { throw RawNegative.SampleError.invalid }
        let frame = try RawNegative(URL(fileURLWithPath: args[2]))
        let box = RawNegative.Region(x: x, y: y, width: w, height: h)
        let id = UUID()
        var session = try RawNegativeSession(frameID: id, source: frame)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            _ = try session.stagePositiveTIFF(in: folder)
            throw RawNegative.SampleError.outside
        } catch RawNegative.SampleError.invalid {}
        try session.select(box)
        session.undo()
        guard session.adjustment == nil, session.canRedo else { throw RawNegative.SampleError.invalid }
        session.redo()
        let full = try session.image()
        guard full.extent.size == CGSize(width: frame.width, height: frame.height) else {
            throw RawNegative.SampleError.invalid
        }
        func pixels(_ image: CIImage) throws -> Data {
            guard let rendered = context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)),
                  let data = rendered.dataProvider?.data else { throw RawNegative.SampleError.invalid }
            return data as Data
        }
        let initial = try pixels(session.image(step: 6))
        let original = try session.image(original: true, step: 6)
        guard try pixels(original) != initial else { throw RawNegative.SampleError.invalid }
        let balance = SIMD3<Float>(0.3, 0, -0.25)
        let preview = try pixels(session.preview(gamma: 0.65, span: 60, balanceEV: balance, step: 6))
        guard preview != initial, session.adjustment?.balanceEV == .zero else { throw RawNegative.SampleError.invalid }
        try session.adjust(gamma: 0.65, span: 60, balanceEV: balance)
        try session.adjust(gamma: 0.65, span: 60, balanceEV: balance)
        session.undo()
        do {
            try session.select(.init(x: -1, y: y, width: w, height: h))
            throw RawNegative.SampleError.outside
        } catch RawNegative.SampleError.invalid {}
        guard session.canRedo, try pixels(session.image(step: 6)) == initial else { throw RawNegative.SampleError.invalid }
        session.redo()
        session.turn(clockwise: true)
        let turned = try session.image(step: 6)
        guard turned.extent.size == CGSize(width: original.extent.height, height: original.extent.width),
              try session.image(original: true, step: 6).extent == turned.extent else {
            throw RawNegative.SampleError.invalid
        }
        let file = try session.stagePositiveTIFF(in: folder)
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetType(source) as String? == "public.tiff",
              let result = CGImageSourceCreateImageAtIndex(source, 0, nil),
              result.bitsPerComponent == 16, result.width == frame.height, result.height == frame.width,
              result.colorSpace?.name == CGColorSpace.sRGB else {
            throw RawNegative.SampleError.invalid
        }
        let saved = try session.encoded()
        do {
            _ = try RawNegativeSession(frameID: UUID(), source: frame, saved: saved)
            throw RawNegative.SampleError.invalid
        } catch RawNegativeSession.Failure.wrongFrame {}
        var reopened = try RawNegativeSession(frameID: id, source: frame, saved: saved)
        guard !reopened.canUndo, reopened.quarterTurns == 1, reopened.adjustment?.box == box,
              try reopened.encoded() == saved else { throw RawNegative.SampleError.invalid }
        reopened.turn(clockwise: false)
        guard try pixels(reopened.image(step: 6)) == preview else { throw RawNegative.SampleError.invalid }
        session.undo()
        session.turn(clockwise: false)
        guard !session.canRedo, session.quarterTurns == 3 else { throw RawNegative.SampleError.invalid }
        let library = folder.appendingPathComponent("library.json")
        let variants = folder.appendingPathComponent("variants.json")
        let empty = Data(#"{"schemaVersion":1,"frames":[]}"#.utf8)
        let present = Data(#"{"schemaVersion":1,"frames":[{"id":"\#(id)"}]}"#.utf8)
        let drafts = RawNegativeDrafts.shared
        let draft = RawNegativeDrafts.url(beside: library, id: id)
        try present.write(to: library)
        try await drafts.save(session, beside: library, replacing: nil) { true }
        let stored = try session.encoded()
        for (base, extra) in [(present, empty), (empty, present), (Data(), empty), (empty, Data())] {
            try base.write(to: library)
            try extra.write(to: variants)
            await drafts.remove([id], beside: library, variants: variants)
            guard try Data(contentsOf: draft) == stored else { throw RawNegative.SampleError.invalid }
        }
        try empty.write(to: variants)
        await drafts.remove([id], beside: library, variants: variants)
        do {
            try await drafts.save(session, beside: library, replacing: nil) { false }
            throw RawNegative.SampleError.invalid
        } catch RawNegativeDrafts.Failure.detached {}
        guard try await drafts.read(draft) == nil else { throw RawNegative.SampleError.invalid }
        print("negative: persisted removal, retained frames, unreadable catalogs and stale window passed")
        print("negative: full frame, compare, manual balance, undo, redo, turn and reopen passed", frame.width, frame.height)
    }

    // Independent stores share no actor. Both creation and replacement must
    // accept exactly one edit of the revision that all the writers opened.
    static func checkDraftWriters(_ original: RawNegativeSession, in folder: URL) async throws {
        let library = folder.appendingPathComponent("library.json")
        let file = RawNegativeDrafts.url(beside: library, id: original.frameID)
        for round in 0..<2 {
            let opened = try await RawNegativeDrafts.shared.read(file)
            guard (opened == nil) == (round == 0) else { throw RawNegative.SampleError.invalid }
            let winners = try await withThrowingTaskGroup(of: Data?.self) { group in
                for i in 0..<4 {
                    group.addTask {
                        var edit = original
                        try edit.adjust(gamma: 0.5 + Float(4 * round + i) / 10, span: 60, balanceEV: .zero)
                        do {
                            try await RawNegativeDrafts().save(edit, beside: library, replacing: opened) { true }
                            return try edit.encoded()
                        } catch RawNegativeDrafts.Failure.conflict { return nil }
                    }
                }
                var saved = [Data]()
                for try await result in group { if let result { saved.append(result) } }
                return saved
            }
            guard winners.count == 1, try Data(contentsOf: file) == winners[0] else {
                throw RawNegative.SampleError.invalid
            }
        }
        print("negative draft: one writer per revision, stored bytes confirmed")
    }

    // A synthetic transmission ramp with an orange border. Check both transfer
    // functions against known linear positives, independently of any RAW file.
    static func checkScan() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("negative.TIFF")
        // One RGB pixel, little-endian TIFF with no ICC tag. ImageIO may still
        // report sRGB on the decoded image. Only the 16-bit file needs this hint.
        for bits: UInt16 in [8, 16] {
            let bytes = 3 * bits / 8
            let words: [UInt16] = [
                0x4949, 42, 8, 0, 10, // header and ten directory entries
                256, 3, 1, 0, 1, 0, 257, 3, 1, 0, 1, 0, // width and height
                258, 3, 3, 0, 134, 0, 259, 3, 1, 0, 1, 0, // depths and compression
                262, 3, 1, 0, 2, 0, 273, 4, 1, 0, 140, 0, // RGB and strip offset
                277, 3, 1, 0, 3, 0, 278, 4, 1, 0, 1, 0, // samples and rows
                279, 4, 1, 0, bytes, 0, 284, 3, 1, 0, 1, 0, // byte count and chunky layout
                0, 0, bits, bits, bits
            ]
            var tiff = words.map { $0.littleEndian }.withUnsafeBytes { Data($0) }
            tiff.append(Data(count: Int(bytes)))
            try tiff.write(to: url)
            do {
                _ = try RawNegative(url)
                throw RawNegative.SampleError.invalid
            } catch RawNegative.SampleError.missingScanProfile where bits == 16 {
            } catch RawNegative.SampleError.unsupported where bits == 8 {}
        }
        let w = 97, h = 61
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let ci = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf])
        let base = SIMD4<Float>(0.85, 0.45, 0.21, 1)
        var negative = [SIMD4<Float>](repeating: base, count: w * h)
        var expected = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 1), count: w * h)
        for y in 24..<h {
            for x in 0..<w {
                let v = Float(x) / Float(w - 1)
                for k in 0..<3 {
                    let value = y < 48 ? v : v / Float(k + 1)
                    expected[y * w + x][k] = value
                    negative[y * w + x][k] = base[k] * pow(1 + 60 * value, -0.65)
                }
            }
        }
        func write(_ name: CFString, custom: CGColorSpace? = nil, format: CIFormat = .RGBA16) throws {
            let image = CIImage(bitmapData: negative.withUnsafeBytes { Data($0) }, bytesPerRow: w * 16,
                                size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: linear)
            try ci.writeTIFFRepresentation(of: image, to: url, format: format, colorSpace: custom ?? CGColorSpace(name: name)!)
        }
        let box = RawNegative.Region(x: 0, y: 0, width: w, height: 24)
        // LittleCMS cmsCreate_sRGBProfile(), serialized with Pillow ImageCms.
        // The matrix/TRC profile may have no Core Graphics name.
        let icc = Data(base64Encoded: """
            AAACTGxjbXMEQAAAbW50clJHQiBYWVogB+oADAAVABcAOwADYWNzcEFQUEwAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
            AAAAAPbWAAEAAAAA0y1sY21zAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAL
            ZGVzYwAAAQgAAAA2Y3BydAAAAUAAAABMd3RwdAAAAYwAAAAUY2hhZAAAAaAAAAAsclhZWgAAAcwAAAAUYlhZWgAA
            AeAAAAAUZ1hZWgAAAfQAAAAUclRSQwAAAggAAAAgZ1RSQwAAAggAAAAgYlRSQwAAAggAAAAgY2hybQAAAigAAAAk
            bWx1YwAAAAAAAAABAAAADGVuVVMAAAAaAAAAHABzAFIARwBCACAAYgB1AGkAbAB0AC0AaQBuAABtbHVjAAAAAAAA
            AAEAAAAMZW5VUwAAADAAAAAcAE4AbwAgAGMAbwBwAHkAcgBpAGcAaAB0ACwAIAB1AHMAZQAgAGYAcgBlAGUAbAB5
            WFlaIAAAAAAAAPbWAAEAAAAA0y1zZjMyAAAAAAABDEIAAAXe///zJQAAB5MAAP2Q///7of///aIAAAPcAADAblhZ
            WiAAAAAAAABvoAAAOPUAAAOQWFlaIAAAAAAAACSfAAAPhAAAtsNYWVogAAAAAAAAYpcAALeHAAAY2XBhcmEAAAAA
            AAMAAAACZmYAAPKnAAANWQAAE9AAAApbY2hybQAAAAAAAwAAAACj1wAAVHsAAEzNAACZmgAAJmYAAA9c
            """, options: .ignoreUnknownCharacters)!
        guard let other = CGColorSpace(iccData: icc as CFData) else { throw RawNegative.SampleError.invalid }
        for (name, space) in [(CGColorSpace.linearSRGB, nil), (CGColorSpace.sRGB, nil),
                              ("LittleCMS sRGB" as CFString, other)] {
            try write(name, custom: space)
            let before = try Data(contentsOf: url)
            let id = UUID()
            var session = try RawNegativeSession(frameID: id, source: RawNegative(url))
            try session.select(box)
            let saved = try session.encoded()
            session.undo()
            guard session.adjustment == nil else { throw RawNegative.SampleError.invalid }
            let restored = try RawNegativeSession(frameID: id, source: RawNegative(url), saved: saved)
            try await checkDraftWriters(restored, in: folder)
            let original = try restored.image(original: true)
            var sample = SIMD4<Float>.zero
            ci.render(original, toBitmap: &sample, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                      format: .RGBAf, colorSpace: linear)
            guard simd_abs(sample - base).max() < 0.001 else { throw RawNegative.SampleError.invalid }
            let file = try restored.stagePositiveTIFF(in: folder)
            guard let image = CIImage(contentsOf: file), image.extent == CGRect(x: 0, y: 0, width: w, height: h),
                  try Data(contentsOf: url) == before else { throw RawNegative.SampleError.invalid }
            var actual = [SIMD4<Float>](repeating: .zero, count: w * h)
            ci.render(image, toBitmap: &actual, rowBytes: w * 16, bounds: image.extent, format: .RGBAf, colorSpace: linear)
            let peak = zip(actual, expected).map { simd_abs($0 - $1).max() }.max()!
            print("negative TIFF:", name, "maximum linear error", peak)
            guard peak < 0.001 else { throw RawNegative.SampleError.invalid }

            // Drafts follow identical copies, never a same-size replacement at the old path.
            let copy = folder.appendingPathComponent("relocated.tiff")
            try before.write(to: copy)
            let moved = try RawNegativeSession(frameID: id, source: RawNegative(copy), saved: saved)
            guard try moved.encoded() == saved else { throw RawNegative.SampleError.invalid }
            let last = negative.count - 1
            let pixel = negative[last]
            negative[last] = base
            try write(name, custom: space)
            negative[last] = pixel
            do {
                _ = try RawNegativeSession(frameID: id, source: RawNegative(url), saved: saved)
                throw RawNegative.SampleError.invalid
            } catch RawNegativeSession.Failure.differentScan {}
            try before.write(to: url)
            let recovered = try RawNegativeSession(frameID: id, source: RawNegative(url), saved: saved)
            guard try recovered.encoded() == saved else { throw RawNegative.SampleError.invalid }
        }
        // Keep the description and primaries but change the shared TRC exponent.
        var altered = icc
        guard let param = altered.range(of: Data("para".utf8)) else { throw RawNegative.SampleError.invalid }
        altered.replaceSubrange((param.lowerBound + 12)..<(param.lowerBound + 16), with: [0, 2, 0x33, 0x33])
        guard let wrongCurve = CGColorSpace(iccData: altered as CFData) else { throw RawNegative.SampleError.invalid }
        try write(CGColorSpace.sRGB, custom: wrongCurve)
        do {
            _ = try RawNegative(url)
            throw RawNegative.SampleError.invalid
        } catch RawNegative.SampleError.unsupported {}
        for (name, format) in [(CGColorSpace.sRGB, CIFormat.RGBA8), (CGColorSpace.displayP3, .RGBA16)] {
            try write(name, format: format)
            do {
                _ = try RawNegative(url)
                throw RawNegative.SampleError.invalid
            } catch RawNegative.SampleError.unsupported {}
        }
        negative[23 * w + w - 1].x = 1
        try write(CGColorSpace.sRGB)
        do {
            _ = try RawNegative(url).validate(.init(box: box))
            throw RawNegative.SampleError.invalid
        } catch RawNegative.SampleError.clipped {}
        print("negative TIFF: rejected 8-bit, unsupported primaries and clipped last site")
    }

    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        let args = CommandLine.arguments
        do {
            try checkBorder()
            try await checkScan()
            if args.dropFirst().first == "--negative" {
                try await checkNegative(args)
                return
            }
        } catch {
            print("FAIL negative: \(error)")
            exit(1)
        }
        if args.count == 4, args[1] == "--frame-rewrite" {
            do { try checkFrameRewrite(URL(fileURLWithPath: args[2]), URL(fileURLWithPath: args[3])) }
            catch {
                print("FAIL RAW frame rewrite: \(error)")
                exit(1)
            }
            return
        }
        let samples = URL(fileURLWithPath: args.count > 1 ? args[1] : "../../curated_RAW_test")
        let breakExposure = ProcessInfo.processInfo.environment["LIBRAW_CHECK_BREAK_EXPOSURE"] == "1"
        let breakOrientation = ProcessInfo.processInfo.environment["LIBRAW_CHECK_BREAK_ORIENTATION"] == "1"
        var failures = 0
        func fail(_ s: String) { failures += 1; print("FAIL " + s) }

        // The keys.
        var decode = DecodeSettings()
        RawDecoderChoice.current = .system
        let appleKey = decode.pixelsKey
        if appleKey.contains("decoder=") { fail("Apple's pixelsKey carries a decoder word: \(appleKey)") }
        // The develop stamp adds `exposureKey` for a RAW (`DevelopStamp.of`): the word there moves it.
        if decode.exposureKey != "|raw=source-reference.2" { fail("Apple's exposureKey is \(decode.exposureKey), not 2.4.1's") }
        RawDecoderChoice.current = .libraw
        if decode.pixelsKey != appleKey + "|decoder=libraw.1" { fail("LibRaw's pixelsKey is \(decode.pixelsKey)") }
        if !decode.exposureKey.hasSuffix("|decoder=libraw.1") { fail("LibRaw's exposureKey (the stamp's) is \(decode.exposureKey)") }
        RawDecoderChoice.current = .system
        print("keys: Apple \(appleKey) · LibRaw \(appleKey)|decoder=libraw.1")

        guard LibRawDecode.isAvailable, let version = LibRawDecode.version else {
            print("FAIL no helper at \(LibRawDecode.executable.path)"); exit(1)
        }
        print("helper: \(LibRawDecode.executable.path), LibRaw \(version)")

        let fm = FileManager.default
        let raws = RawFolder.files(samples)
        guard !raws.isEmpty else { print("FAIL no RAW file in \(samples.path): the repository carries four (curated_RAW_test/README.md)"); exit(1) }

        decode = DecodeSettings()
        let lens = LensResolution.off(decode, isRAW: true)
        print("| file | LibRaw | size | aspect Δ | corr | ΔEV vs Apple | WB R/B 3500→7500 K | pick | ms |")
        print("|---|---|---|---:|---:|---:|---|---|---:|")
        var decoded = 0
        var readByLibRaw: [URL] = []
        for url in raws { autoreleasepool {
            let name = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            RawDecoderChoice.current = .system
            let apple = RawExposure.prepare(url, settings: decode, longEdge: 1024, lens: lens)
            RawDecoderChoice.current = .libraw
            let start = Date()
            var refusal = ""
            let lib: RawExposure.Prepared?
            do { lib = try RawExposure.prepared(url, settings: decode, longEdge: 1024, lens: lens) }
            catch { lib = nil; refusal = "\(error)" }
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            RawDecoderChoice.current = .system
            guard let lib else {
                print("| \(name) | none: \(refusal.isEmpty ? "no picture" : refusal) | | | | | | | |")
                if apple == nil { fail("\(name): neither decoder reads it") }
                // A format LibRaw has no reader for is its table's business; anything else it says is a file that does not read.
                if !refusal.isEmpty && !refusal.contains("Unsupported file format") { fail("\(name): LibRaw cannot read the file: damaged, or a camera to report (\(refusal))") }
                if refusal.isEmpty { fail("\(name): LibRaw gave no picture and said nothing") }
                return
            }
            guard lib.facts.decoderVersion.hasPrefix("libraw") else {
                fail("\(name): LibRaw was chosen and the picture is \(lib.facts.decoderVersion)'s")
                return
            }
            decoded += 1
            readByLibRaw.append(url)
            var image = lib.image
            if breakOrientation { image = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1)).transformed(by: .init(translationX: 0, y: image.extent.height)) }
            let e = image.extent.integral
            if max(e.width, e.height) != 1024 { fail("\(name): LibRaw's picture is \(Int(e.width))×\(Int(e.height)), not 1024 long") }
            guard let apple else { print("| \(name) | \(lib.facts.decoderVersion) | \(Int(e.width))×\(Int(e.height)) | (Apple cannot read it) | | | | | \(ms) |"); return }
            let ae = apple.image.extent.integral
            let aspect = abs(Double(e.width / e.height) / Double(ae.width / ae.height) - 1)
            if aspect > 0.02 { fail("\(name): aspect \(e.width)×\(e.height) against Apple's \(ae.width)×\(ae.height)") }
            // The whole frame is Core Image's to the pixel: the size every export and crop was planned with.
            if let size = LibRawDecode.appleSize(url), lib.sourcePixels != Double(size.width * size.height) {
                fail("\(name): LibRaw's frame has \(Int(lib.sourcePixels)) pixels, Core Image's \(size.width)×\(size.height)")
            }
            guard let la = luminance(apple.image), let lb = luminance(image) else { fail("\(name): no luminance"); return }
            let corr = correlation(la, lb)
            if corr < correlationBar { fail("\(name): correlation \(String(format: "%.3f", corr)) with Apple's decode") }
            // Two readings, and the nearer one held: an exposure that is wrong moves both.
            let mean = log2(lb.y.reduce(0, +) / max(la.y.reduce(0, +), 1e-12)), mid = midtoneEV(la, lb)
            let ev = (abs(mid) < abs(mean) ? mid : mean) + (breakExposure ? 1 : 0)
            if abs(ev) > exposureBar { fail("\(name): LibRaw's exposure is \(String(format: "%+.2f", ev)) EV from Apple's") }
            // White balance: 3500 K and 7500 K custom.
            var warm = decode, cool = decode
            cool.setCustom(temperature: 3500, tint: 0); warm.setCustom(temperature: 7500, tint: 0)
            RawDecoderChoice.current = .libraw
            let c = RawExposure.prepare(url, settings: cool, longEdge: 256, lens: lens).map { rgbMean($0.image) }
            let w = RawExposure.prepare(url, settings: warm, longEdge: 256, lens: lens).map { rgbMean($0.image) }
            let pick = NeutralPick.decodeBalance(url: url, settings: decode, at: CGPoint(x: 0.5, y: 0.5), start: (5500, 0))
            RawDecoderChoice.current = .system
            var wbText = "-"
            if let c, let w {
                let rc = c.x / max(c.z, 1e-9), rw = w.x / max(w.z, 1e-9)
                wbText = String(format: "%.2f→%.2f", rc, rw)
                if !(rw > rc * 1.1) { fail("\(name): 7500 K is not warmer than 3500 K (R/B \(wbText))") }
            } else { fail("\(name): a custom white balance did not decode") }
            let pickText = pick.map { String(format: "%.0f K %+.0f", $0.temperature, $0.tint) } ?? "none (dark or clipped centre)"
            if let pick, !(NeutralPick.temperatureRange.contains(pick.temperature) && NeutralPick.tintRange.contains(pick.tint)) {
                fail("\(name): the pick is out of range")
            }
            print("| \(name) | \(lib.facts.decoderVersion) | \(Int(e.width))×\(Int(e.height)) | \(String(format: "%.2f%%", aspect * 100)) | \(String(format: "%.3f", corr)) | \(String(format: "%+.2f", ev)) | \(wbText) | \(pickText) | \(ms) |")
            FileHandle.standardError.write(Data(String(format: "footprint after %@: %.2f GB\n", name, footprintGB()).utf8))
        } }
        if decoded == 0 { fail("LibRaw decoded none of \(raws.count) files") }

        // The size of a RAW Apple cannot size, with LibRaw chosen (`LibRawDecode.size`, `ImportService.rawSize`, public
        // PR #161): the frame the decode makes, asked for without decoding the picture. A frame is made for every file a
        // library's row is carried into Develop (`ImportService.adoptLibraryFiles`), so a decode there would be a whole
        // second decode per file before its develop (a 45 MP NEF: 1.3 s, 2.5 GB in the helper, 727 MB written).
        // Only the files LibRaw decoded: one it refuses has no LibRaw size, and is Apple's (`RawDecoderChoice.forFile`).
        var slowest = (name: "", seconds: 0.0)
        for url in readByLibRaw {
            let name = url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            let start = Date()
            let size = LibRawDecode.size(url)
            let seconds = Date().timeIntervalSince(start)
            if seconds > slowest.seconds { slowest = (name, seconds) }
            guard let size else { fail("\(name): LibRaw gives no size"); continue }
            // The decode is cut to Core Image's frame where it is within 4 px of it: the size is the decode's to that.
            if let apple = LibRawDecode.appleSize(url), abs(apple.width - size.width) > 4 || abs(apple.height - size.height) > 4 {
                fail("\(name): LibRaw's size \(size.width)×\(size.height) is not Core Image's \(apple.width)×\(apple.height)")
            }
        }
        if slowest.seconds > sizeBar { fail(String(format: "sizing %@ took %.2f s: a decode, not a header (bar %.2f s)", slowest.name, slowest.seconds, sizeBar)) }
        print(String(format: "size: %d files, the slowest %@ in %.3f s", readByLibRaw.count, slowest.name, slowest.seconds))
        // A RAW Apple cannot size: a sample with its camera's model renamed, which LibRaw still opens (an Olympus XZ-10 ORF
        // was PR #161's). Apple reads no size off its header and its RAW filter does not open it; LibRaw's size of it is
        // its decode's.
        // The first sample that is such a file once renamed (LibRaw too knows some bodies by their model) is the case.
        var apart = false
        for sample in readByLibRaw where sample.pathExtension.lowercased() != "dng" {
            guard let renamed = renamedModel(sample) else { continue }
            defer { try? fm.removeItem(at: renamed) }
            let header = CGImageSourceCreateWithURL(renamed as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            guard header?[kCGImagePropertyPixelWidth] == nil, CIRAWFilter(imageURL: renamed)?.outputImage == nil,
                  let made = try? LibRawDecode.decoded(renamed, settings: DecodeSettings()) else { continue }
            let size = LibRawDecode.size(renamed)
            if size?.width != made.width || size?.height != made.height {
                fail("\(sample.lastPathComponent) renamed: LibRaw's size \(size.map { "\($0.width)×\($0.height)" } ?? "none") is not its decode's \(made.width)×\(made.height)")
            }
            print("a RAW Apple cannot size (\(sample.lastPathComponent), its model renamed): LibRaw's size \(size.map { "\($0.width)×\($0.height)" } ?? "none"), its decode's \(made.width)×\(made.height)")
            apart = true
            break
        }
        if !apart { print("SKIPPED a RAW Apple cannot size: no sample renamed is one (Apple still reads it, or LibRaw does not)") }

        // No helper: no picture, and the failure says why — never Apple's decode in LibRaw's place.
        setenv("SPEKTRALAB_RAW_HOST", "/nonexistent/spkraw-host", 1)
        if let first = raws.first {
            do {
                let p = try RawExposure.prepared(first, settings: decode, longEdge: 256, lens: lens, decoder: .libraw)
                fail("with no helper the decode made a picture (\(p?.facts.decoderVersion ?? "none"))")
            } catch let refusal as LibRawDecode.Refusal {
                if refusal.failure != .missing { fail("with no helper the failure is \(refusal.failure), not missing") }
                if LibRawFailure.of(refusal.description) != .missing { fail("the failure's record does not read back: \(refusal)") }
            } catch { fail("with no helper: \(error)") }
        }
        unsetenv("SPEKTRALAB_RAW_HOST")
        print("no helper: no picture, said as missing")

        print(failures == 0 ? "PASS libraw_decode_check (\(decoded) of \(raws.count) files decoded by LibRaw)"
                            : "FAIL libraw_decode_check: \(failures) failure(s)")
        exit(failures == 0 ? 0 : 1)
    }
}
