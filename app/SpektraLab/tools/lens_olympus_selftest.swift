// lens_olympus_selftest.swift — issue #144: an Olympus / OM System ORF's own lens parameters (LensProfileReader.olympus),
// applied by the app where LibRaw decodes (Core Image corrects these files itself); automatic by camera make and model
// where the RAW names no lens (LensDatabase.Match.camera); a default lens per camera (LensDefaults); and 色差, the
// lateral chromatic aberration's switch (LensResolution.adjustsChromaticAberration). Part of tools/lens_profile_selftest.sh's
// binary.
//
// Always: an ORF made here (an OM SYSTEM MakerNote with ImageProcessing's 0x150A, 0x150C, 0x0614/0x0615 and 0x1113,
// CameraSettings' MacroMode) read back; the model at a radius on a 3:2 crop of the 4:3 picture; Microscope mode declined;
// the reading LibRaw's alone; the keys under each decoder (Apple's: what they were, byte for byte); the camera match and
// the default on a scratch database; 色差's word and step.
//
// With ORF samples (`LENS_ORF_SAMPLES`, by default the worktree's build/orf-samples — CC0 files from raw.pixls.us, never
// in the repository; absent, the run says SKIPPED loudly, AGENTS.md trap 26): per file, the app's correction from the
// file's own parameters against Core Image's own correction of the same file (radial residual, a scale and shift removed,
// at 3000 px wide; the bar 0.1 % of the half-diagonal wherever uncorrected is larger), on Core Image's decode and on
// LibRaw's (the helper at SPEKTRALAB_RAW_HOST; absent, SKIPPED); and under Apple's decoder the engine's and the stock
// decodes bit for bit what they were.
//
//   LENS_SELFTEST_DISABLE_STEP=1 tools/lens_profile_selftest.sh   # the app's step left out: the ORF cases must fail

import CoreImage
import Foundation
import ImageIO

extension LensProfileSelftest {
    // MARK: - an ORF made here

    /// A little-endian ORF ("IIRO"): IFD0 (Make, Model, the EXIF IFD), the EXIF IFD (the MakerNote), the MakerNote as an
    /// OM System body writes it ("OM SYSTEM\0\0\0" + "II" + version, offsets from its start) with CameraSettings and
    /// ImageProcessing.
    static func olympusORF(distortion: [Float], aberration: [Float], whole: (Int, Int), crop: [Int], macro: Int = 0,
                           make: String = "OM Digital Solutions", model: String = "TG-7") -> Data {
        var b = [UInt8]()
        func u16(_ v: Int) { b += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        func u32(_ v: Int) { u16(v & 0xFFFF); u16((v >> 16) & 0xFFFF) }
        func at(_ o: Int, _ v: Int) { b[o] = UInt8(v & 0xFF); b[o + 1] = UInt8((v >> 8) & 0xFF); b[o + 2] = UInt8((v >> 16) & 0xFF); b[o + 3] = UInt8((v >> 24) & 0xFF) }
        func pad() { while b.count % 2 == 1 { b.append(0) } }
        b += Array("IIRO".utf8); u32(8)
        // IFD0: Make, Model, ExifIFD.
        let ifd0 = b.count
        u16(3)
        let makeBytes = Array(make.utf8) + [0], modelBytes = Array(model.utf8) + [0]
        u16(0x10F); u16(2); u32(makeBytes.count); let makeAt = b.count; u32(0)
        u16(0x110); u16(2); u32(modelBytes.count); let modelAt = b.count; u32(0)
        u16(0x8769); u16(4); u32(1); let exifAt = b.count; u32(0)
        u32(0)
        at(makeAt, b.count); b += makeBytes; pad()
        at(modelAt, b.count); b += modelBytes; pad()
        // The EXIF IFD: the MakerNote.
        at(exifAt, b.count)
        u16(1)
        u16(0x927C); u16(7); let noteCountAt = b.count; u32(0); let noteAt = b.count; u32(0)
        u32(0)
        let note = b.count
        at(noteAt, note)
        b += Array("OM SYSTEM".utf8) + [0, 0, 0] + Array("II".utf8) + [4, 0]
        // The MakerNote's IFD: CameraSettings (0x2020) and ImageProcessing (0x2040), type 13, offsets from `note`.
        u16(2)
        u16(0x2020); u16(13); u32(1); let settingsAt = b.count; u32(0)
        u16(0x2040); u16(13); u32(1); let processingAt = b.count; u32(0)
        u32(0)
        at(settingsAt, b.count - note)
        u16(1); u16(0x0300); u16(3); u32(1); u16(macro); u16(0); u32(0)
        at(processingAt, b.count - note)
        u16(5)
        u16(0x0614); u16(4); u32(1); u32(whole.0)
        u16(0x0615); u16(4); u32(1); u32(whole.1)
        u16(0x1113); u16(3); u32(4); let cropAt = b.count; u32(0)
        u16(0x150A); u16(11); u32(distortion.count); let distAt = b.count; u32(0)
        u16(0x150C); u16(11); u32(aberration.count); let caAt = b.count; u32(0)
        u32(0)
        at(cropAt, b.count - note); crop.forEach(u16)
        at(distAt, b.count - note); distortion.forEach { u32(Int($0.bitPattern)) }
        at(caAt, b.count - note); aberration.forEach { u32(Int($0.bitPattern)) }
        at(noteCountAt, b.count - note)
        _ = ifd0
        return Data(b)
    }

    static let tg7Distortion: [Float] = [-0.11510533, -0.00867847, 0.00447992, 1.0]
    static let tg7Aberration: [Float] = [0.000397227, 0.0001298815, 0, 0.0005260416, 0.0002985482, 0]

    static func olympusSynthetic() {
        // A TG-6's 3:2 frame: the band 0, 164, 3999, 2835 of the 4000 × 3000 picture.
        let data = olympusORF(distortion: tg7Distortion, aberration: tg7Aberration, whole: (4000, 3000), crop: [0, 164, 3999, 2835])
        guard let t = LensProfileReader.TIFF(data: data), let p = LensProfileReader.olympusParameters(t) else {
            expect(false, "an ORF made here reads its MakerNote"); return
        }
        expect(p.distortion == tg7Distortion.map(Double.init) && p.aberration == tg7Aberration.map(Double.init),
               "0x150A and 0x150C read as written (four and six floats)")
        expect(p.whole?.width == 4000 && p.whole?.height == 3000 && p.crop == [0, 164, 3999, 2835] && p.macroMode == 0,
               "the whole picture, the camera's crop of it and MacroMode read")
        guard let profile = LensProfileReader.olympusProfile(p) else { expect(false, "an ORF's parameters make a profile"); return }
        expect(profile.source == .olympusEmbedded, "an ORF's profile says where it came from")
        // D at the frame's corner: r over the 3:2 frame's half-diagonal is s = 2405.2 / 2500 of the whole picture's.
        let s = hypot(2000.0, 1336.0) / 2500, k = tg7Distortion.map(Double.init)
        func want(_ r: Double) -> Double { let q = (s * r) * (s * r); return k[3] * (1 + k[0] * q + k[1] * q * q + k[2] * q * q * q) }
        let worst = stride(from: 0.0, through: 1.2, by: 0.05).map { abs((profile.distortion?.at($0) ?? 0) - want($0)) }.max() ?? 1
        expect(worst < 2e-6, String(format: "D = scale·(1 + k2 r² + k4 r⁴ + k6 r⁶), r over the whole 4:3 picture's half-diagonal (worst %.1e)", worst))
        expect(abs(profile.centre.x - 0.5) < 1e-9 && abs(profile.centre.y - 0.5) < 1e-9, "the centre is the whole picture's, in the frame (the band is centred)")
        expect(LensProfileReader.olympusProfile(p, includeCA: true)?.redScale != nil, "0x150C makes red's and blue's scales when asked")
        var micro = p; micro.macroMode = 2
        expect(LensProfileReader.olympusProfile(micro) == nil, "Microscope mode (MacroMode 2) is declined: no sample verified its coefficients")
        var flat = p; flat.distortion = [0, 0, 0, 1]; flat.aberration = nil
        expect(LensProfileReader.olympusProfile(flat) == nil, "an XZ-2's zeros correct nothing")
        expect(LensProfileReader.olympusParameters(LensProfileReader.TIFF(data: olympusORF(distortion: tg7Distortion, aberration: tg7Aberration,
            whole: (4000, 3000), crop: [0, 0, 3999, 2999], make: "NIKON"))!) == nil, "another maker's file carries no Olympus parameters")

        // LibRaw's alone, and the keys under each decoder.
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let orf = scratch.appendingPathComponent("P0001.ORF")
        try? data.write(to: orf)
        expect(LensProfileReader.profile(orf, libRaw: false) == nil && LensProfileReader.profile(orf, libRaw: true)?.source == .olympusEmbedded,
               "an ORF's own profile is read for LibRaw's decode only")
        var on = DecodeSettings(); on.lensCorrection = true
        let nef = URL(fileURLWithPath: "/nowhere/DSC0001.NEF")
        LensResolver.forgetAll()
        let was = RawDecoderChoice.current
        RawDecoderChoice.current = .system
        let appleWord = LensCorrection.word(source: orf, decode: on)
        expect(appleWord.isEmpty && on.pixelsKey(source: orf) == on.pixelsKey, "under Apple's decoder an ORF's key is what it was (Core Image corrects it)")
        RawDecoderChoice.current = .libraw
        let r = LensResolver.current(orf, decode: on)
        expect(r.corrector == .embedded && r.base.profile?.source == .olympusEmbedded && r.word == "|lens=olympus-embedded.1",
               "under LibRaw's an ORF is the app's, from its own parameters, and its word moves (\(r.word))")
        let n = LensResolver.current(nef, decode: on)
        expect(n.corrector == .nobody && n.why == .libRawNoCoreImage && n.word.isEmpty,
               "under LibRaw's a Nikon is nobody's (Core Image does not correct LibRaw's pixels), and says so; its key is unmoved")
        // An answer kept under one decoder is not the other's.
        RawDecoderChoice.current = .system
        LensResolver.keep(.init(corrector: .coreImage, why: .coreImage, settled: true), for: orf, pick: nil)
        expect(LensResolver.current(orf, decode: on).corrector == .coreImage, "an answer kept under Apple's decoder is read under it")
        RawDecoderChoice.current = .libraw
        expect(LensResolver.current(orf, decode: on).corrector == .embedded, "… and never under LibRaw's")
        RawDecoderChoice.current = .system
        var hole = HalfFramePair.Hole(path: "P0001.ORF", frame: nil); hole.decode = on
        let k0 = HalfFramePair.meterKey(hole: hole, method: "m")
        RawDecoderChoice.current = .libraw
        expect(HalfFramePair.meterKey(hole: hole, method: "m") != k0, "under LibRaw's an ORF hole's reading is of the corrected picture")
        RawDecoderChoice.current = was
        LensResolver.forgetAll()

        aberrationSwitchCases()
        cameraCases()
    }

    /// 色差: live only where the app corrects with a profile that carries an aberration; on, its word and its step; off,
    /// neither.
    static func aberrationSwitchCases() {
        var on = DecodeSettings(); on.lensCorrection = true
        let nef = URL(fileURLWithPath: "/nowhere/CA0001.NEF")
        var p = LensProfile(source: .file, distortion: .init(radii: [0, 1], values: [1, 1.01]))
        p.redScale = .init(radii: [0, 1], values: [1, 1.0005]); p.blueScale = .init(radii: [0, 1], values: [1, 0.9995])
        LensResolver.keep(.init(corrector: .database, why: .exif, profile: p, source: "file.1:CA@0123456789abcdef", settled: true), for: nef, pick: nil)
        let r = LensResolver.current(nef, decode: on)
        expect(r.adjustsChromaticAberration && r.amounts.chromaticAberration && r.word.hasSuffix(",ca") && !r.geometryWord.contains("ca"),
               "a profile with an aberration: 色差 is live, on by default, in the word, not in the geometry's (\(r.word))")
        expect(LensResolution.step(p, r.amounts)?.redScale != nil, "… and the step applies it")
        var off = on; off.lensChromaticAberration = false
        let ro = LensResolver.current(nef, decode: off)
        expect(!ro.amounts.chromaticAberration && !ro.word.contains(",ca") && LensResolution.step(p, ro.amounts)?.redScale == nil,
               "色差 off: no aberration in the step, none in the word")
        var q = p; q.redScale = nil; q.blueScale = nil
        LensResolver.keep(.init(corrector: .database, why: .exif, profile: q, source: "file.1:CA@0123456789abcdef", settled: true), for: nef, pick: nil)
        expect(!LensResolver.current(nef, decode: on).adjustsChromaticAberration && LensResolver.current(nef, decode: off).word == LensResolver.current(nef, decode: on).word,
               "a profile with none: 色差 is greyed and moving it moves no key")
        LensResolver.forgetAll()
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        let s = (try? enc.encode(off)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        expect(s.contains("\"lensChromaticAberration\":false") && !((try? enc.encode(on)).map { String(decoding: $0, as: UTF8.self) } ?? "").contains("lensChromatic")
               && (try? JSONDecoder().decode(DecodeSettings.self, from: Data(s.utf8)))?.lensChromaticAberration == false,
               "色差 is written only when off, and reads back")
        expect(off.lensRestWord.contains("|lc=0"), "a meter's rest word names 色差 off")
    }

    /// A fixed-lens camera's profile matched by its make and model (the RAW names no lens), and the person's default.
    static func cameraCases() {
        let home = scratch.appendingPathComponent("camera", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let tg7lcp = attributeForm.replacingOccurrences(of: "stCamera:Make=\"Canon\" stCamera:Model=\"Canon EOS R\" stCamera:Lens=\"RF45mm F1.2 STM\" stCamera:LensID=\"61182\"",
                                                      with: "stCamera:Make=\"OM Digital Solutions\" stCamera:Model=\"TG-7\"")
            .replacingOccurrences(of: "stCamera:CameraPrettyName=\"Canon EOS R\" stCamera:LensPrettyName=\"Canon RF 45mm F1.2 STM\"",
                                  with: "stCamera:CameraPrettyName=\"OM System TG-7\" stCamera:LensPrettyName=\"OM System TG-7 lens\"")
        let file = home.appendingPathComponent("TG-7.lcp")
        try? Data(tg7lcp.utf8).write(to: file)
        let other = home.appendingPathComponent("Canon (Canon RF 45mm F1.2 STM) - RAW.lcp")
        try? Data(attributeForm.utf8).write(to: other)
        let db = LensDatabase(url: LensDatabase.file(in: home))
        _ = wait { try await db.add(file: file) }
        _ = wait { try await db.add(file: other) }
        let tg7 = LensDatabase.Frame(make: "OM Digital Solutions", model: "TG-7", lens: "", focal: 4.5, focal35: 25, fNumber: 2, width: 4000, height: 3000)
        let rec = (try? wait { try await db.recommended(for: tg7) }.get()) ?? []
        expect(rec.first?.match == .camera && rec.first?.lens.name == "OM System TG-7 lens",
               "a TG-7's RAW names no lens: the one lens profiled on its make and model is matched by camera (\(rec.map { "\($0.lens.name) \($0.match)" }))")
        var named = tg7; named.lens = "Some Lens 12mm F2"
        expect(!((try? wait { try await db.recommended(for: named) }.get()) ?? []).contains { $0.match == .camera },
               "a frame that names a lens is never matched by its camera")
        var another = tg7; another.model = "TG-6"
        expect(!((try? wait { try await db.recommended(for: another) }.get()) ?? []).contains { $0.match == .camera || $0.match == .exif },
               "another model is not this camera (exact only, as automatic's rule is)")
        LensResolver.configure(database: db, verdicts: home.appendingPathComponent("verdicts.json"), defaults: home.appendingPathComponent("camera-defaults.json"))
        let fake = URL(fileURLWithPath: "/nowhere/TG7_0001.ORF")
        // Under LibRaw's (a made-up file reads no parameters): the camera's profile.
        let was = RawDecoderChoice.current
        RawDecoderChoice.current = .libraw
        let auto = waitFor { await LensResolver.automatic(fake, frame: tg7, measure: false) }
        expect(auto.corrector == .database && auto.why == .camera && auto.lens?.name == "OM System TG-7 lens",
               "automatic takes the camera's one profile where the frame names no lens (\(auto.why.text))")
        // The person's default for the camera: automatic's first answer, kept in its file, and removable.
        let canonKey = "Canon/Canon RF 45mm F1.2 STM"
        expect(LensDefaults.set(.init(key: canonKey, name: "Canon RF 45mm F1.2 STM"), for: tg7), "a default is made for a camera")
        RawDecoderChoice.current = .system
        CoreImageVerdicts.record(.init(supported: true, corrects: true, difference: 0.3), for: tg7)
        let d = waitFor { await LensResolver.automatic(fake, frame: tg7, measure: false) }
        expect(d.corrector == .database && d.why == .cameraDefault && d.lens?.key == canonKey,
               "the default comes before Core Image's own correction (\(d.why.text))")
        LensDefaults.load(from: home.appendingPathComponent("camera-defaults.json"))
        expect(LensDefaults.lookup(tg7)?.key == canonKey && LensDefaults.lookup(another) == nil, "it is kept in its file, for this camera only")
        var withLens = tg7; withLens.lens = "M.Zuiko 12mm"
        expect(LensDefaults.lookup(withLens) == nil, "a default made where the EXIF names no lens is not another lens's")
        LensDefaults.set(nil, for: tg7)
        LensDefaults.load(from: home.appendingPathComponent("camera-defaults.json"))
        expect(LensDefaults.lookup(tg7) == nil, "and removed, from the file too")
        let back = waitFor { await LensResolver.automatic(fake, frame: tg7, measure: false) }
        expect(back.corrector == .coreImage, "without it, Core Image's correction again")
        RawDecoderChoice.current = was
        LensResolver.configure(database: nil)
    }

    // MARK: - the samples

    static func olympusSamples() {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LENS_ORF_SAMPLES"] ?? "build/orf-samples")
        let files = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "orf" }.sorted { $0.path < $1.path }
        guard !files.isEmpty else {
            return print("SKIPPED: no ORF samples at \(root.path) — the Olympus cases did not run (CC0 samples: raw.pixls.us, OM System TG-7)")
        }
        print("\n\(files.count) ORF samples under \(root.path)\(disableStep ? "  [LENS_SELFTEST_DISABLE_STEP: the app's step is left out]" : "")")
        let libRaw = LibRawDecode.isAvailable
        if !libRaw { print("SKIPPED: no LibRaw helper (SPEKTRALAB_RAW_HOST) — the ORF cases on LibRaw's decode did not run") }
        for url in files {
            guard let t = LensProfileReader.tiff(url), let p = LensProfileReader.olympusParameters(t) else {
                print("\(url.lastPathComponent): no Olympus parameters"); continue
            }
            guard let profile = LensProfileReader.olympusProfile(p, includeCA: false), profile.distortion != nil else {
                print("\(url.lastPathComponent): parameters correct nothing (\(p.distortion ?? []))"); continue
            }
            let facts = Facts(url)
            print("\n\(url.lastPathComponent) — \(facts.camera), \(p.lens ?? "fixed lens"), \(facts.focal) mm; 0x150A \(p.distortion ?? []), crop \(p.crop ?? [])")
            expect(facts.supported, "\(url.lastPathComponent): Core Image supports its lens correction (the ground truth here)")
            let applied: LensProfile? = disableStep ? nil : profile
            let w = 3000
            let ci = Oracle.render(Oracle.decode(url, profile: nil, apple: true), width: w, space: Oracle.srgb).luma
            let un = Oracle.render(Oracle.decode(url, profile: nil), width: w, space: Oracle.srgb).luma
            let app = Oracle.render(Oracle.decode(url, profile: applied, hide: false), width: w, space: Oracle.srgb).luma
            let R = hypot(Double(ci.w), Double(ci.h)) / 2
            let ru = Oracle.residuals(ci, un), ra = Oracle.residuals(ci, app)
            func report(_ name: String, _ r: [(Oracle.Patch, Double)]) -> Double {
                let m = r.map { abs($0.1) }.max() ?? .nan
                print(String(format: "  %@: max %.2f px (%.3f %% of the half-diagonal), %d patches to r %.2f", name, m, 100 * m / R, r.count,
                             r.map(\.0.r).max() ?? 0))
                return m
            }
            _ = report("Core Image's uncorrected decode vs its corrected one", ru)
            let ma = report("Core Image's uncorrected decode + the file's parameters", ra)
            expect(ra.count >= 60 && ma / R <= 0.001 && (ra.map(\.0.r).max() ?? 0) >= 0.8,
                   "\(url.lastPathComponent): the file's parameters are Core Image's correction to 0.1 % of the half-diagonal, out to the corners")
            if libRaw {
                var d = DecodeSettings(); d.lensCorrection = true
                let was = RawDecoderChoice.current
                RawDecoderChoice.current = .libraw
                LensResolver.forgetAll()
                let asked = d
                let resolved = waitFor { await LensResolver.resolve(url, decode: asked) }
                expect(resolved.corrector == .embedded && resolved.base.profile?.source == .olympusEmbedded,
                       "\(url.lastPathComponent): under LibRaw's decode automatic is the file's own parameters (\(resolved.why.text))")
                if disableStep { LensResolver.keep(.init(corrector: .nobody, why: .off, settled: true), for: url, pick: nil) }
                let lr = RawExposure.prepare(url, settings: d, longEdge: nil)?.image
                RawDecoderChoice.current = was
                LensResolver.forgetAll()
                if let lr {
                    let lrl = Oracle.render(lr, width: w, space: Oracle.srgb).luma
                    let rl = Oracle.residuals(ci, lrl)
                    let ml = report("LibRaw's decode, corrected by the app (as the app makes it)", rl)
                    expect(rl.count >= 60 && ml / R <= 0.001, "\(url.lastPathComponent): LibRaw's decode, corrected by the app, is Core Image's geometry to 0.1 %")
                } else { expect(false, "\(url.lastPathComponent): LibRaw decodes it") }
            }
            // Apple's decoder: nothing moved, bit for bit (as for a Nikon and a Canon).
            let was = RawDecoderChoice.current
            RawDecoderChoice.current = .system
            identityCase(url)
            RawDecoderChoice.current = was
        }
    }
}
