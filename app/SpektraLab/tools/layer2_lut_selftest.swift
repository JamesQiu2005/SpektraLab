// layer2_lut_selftest.swift — the LUT's step of Layer 2 on this Mac's GPU (DESIGN 2.5.0 §7, "What a LUT does to the
// picture"; the owner's D6; RFC edit-presets-and-luts "Verification"). The app's own kernels, compiled from the app's
// own string with safe math (`Layer2Kernel`, `Layer2LUT`):
//
//   - **the identity table is the identity** for every colour under every encoding — neutrals, saturated Display P3
//     colours outside sRGB, values the pass carries past 0…1 — at 2³, 17³, 33³ and 65³, at 30 %, 50 % and 100 %;
//   - **known tables do their own arithmetic**: R and B swapped, and saturation halved, held to the step written here
//     in Swift (`Layer2LUT.apply`, statement for statement) under each encoding and at two intensities; after a
//     global adjustment (the LUT is the last step) and after a full-coverage 成片 layer (the same place in the local pass);
//   - **the disabled path costs nothing, by count**: no LUT, off, 0 %, a missing asset, a damaged copy, Layer 2 off —
//     no LUT variant compiled, no table bound, and the picture today's to the bit; on, one variant and one binding;
//   - **parse and upload once an asset**: ten passes read the managed copy once and upload it once; memory pressure lets
//     it go, and the next pass reads it again;
//   - **switching LUTs while passes are in flight**: 64 passes on many threads, two LUTs alternating, each picture its
//     own LUT's;
//   - the histogram sees the LUT; an HDR picture holds it back (`FrameEdit.drawn`); the block's layout is 160 bytes.
//
//     layer2_lut_selftest              # the checks
//     layer2_lut_selftest --self-test  # each broken rule of the kernel must be caught
//     layer2_lut_selftest --measure    # the cost at a preview's size and at 45 MP, 17³ 33³ 65³ (not graded)
import CoreGraphics
import Foundation
import Metal
import simd

struct Mutation {
    var name: String
    var kernel: (String) -> String
    static let all: [Mutation] = [
        Mutation(name: "the clamp's remainder not added back") { $0.replacingOccurrences(of: "l2LutLookup(t, L.n, p) + (e - k);", with: "l2LutLookup(t, L.n, p);") },
        Mutation(name: "no way back to Display P3") { $0.replacingOccurrences(of: "o = l2LutEncode3(float3(dot(L.outR.xyz, lin), dot(L.outG.xyz, lin), dot(L.outB.xyz, lin)), 0u);", with: "o = l2LutEncode3(lin, 0u);") },
        Mutation(name: "the intensity ignored") { $0.replacingOccurrences(of: "return L.intensity >= 1.0f ? o : mix(c, o, L.intensity);", with: "return o;") },
        Mutation(name: "the LUT before the global adjustments") { s in
            s.replacingOccurrences(of: "c = l2Apply(c, uv, u, curves);\n    L2_LUT_STEP(c, u)\n    dst[p]", with: "L2_LUT_STEP(c, u)\n    c = l2Apply(c, uv, u, curves);\n    dst[p]")
        },
    ]
}

@main struct Layer2LUTSelftest {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failed: [String] = []
    static func expect(_ ok: Bool, _ name: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed.append(name()); if !quiet { print("FAIL: \(name())") } }
    }
    nonisolated(unsafe) static var quiet = false

    static func main() async {
        guard let device = MTLCreateSystemDefaultDevice() else { print("layer2_lut_selftest: no Metal device"); exit(1) }
        let args = CommandLine.arguments
        if args.contains("--measure") { await measure(device); exit(0) }
        if args.contains("--self-test") {
            var caught = 0
            for m in Mutation.all {
                let broken = Layer2Kernel.source
                let source = m.kernel(broken)
                guard source != broken else { print("MUTATION DOES NOT APPLY: \(m.name)"); continue }
                passed = 0; failed = []; quiet = true
                guard let r = try? Layer2Renderer(device: device, source: source) else { print("did not compile: \(m.name)"); continue }
                kernelChecks(r)
                if failed.isEmpty { print("NOT CAUGHT: \(m.name)") } else { caught += 1; print("caught: \(m.name) (\(failed.count) checks red)") }
            }
            print("layer2_lut_selftest --self-test: \(caught) of \(Mutation.all.count) broken rules caught")
            exit(caught == Mutation.all.count ? 0 : 1)
        }
        guard let r = try? Layer2Renderer(device: device) else { print("layer2_lut_selftest: the kernels did not compile"); exit(1) }
        disabled(r)            // first: on a fresh renderer, no LUT variant is made by any of these
        kernelChecks(r)
        await oncePerAsset(r)
        inFlight(r)
        await local(device)
        histogram(r)
        hdr()
        layout()
        print("Layer 2 LUT: \(passed) passed, \(failed.count) failed")
        exit(failed.isEmpty ? 0 : 1)
    }

    // MARK: the card

    /// Neutrals; Display P3's primaries and secondaries (outside sRGB) and colours near them; a deterministic spread.
    static let card: [SIMD3<Float>] = {
        var c: [SIMD3<Float>] = stride(from: 0, through: 1, by: 0.05).map { SIMD3(repeating: Float($0)) }
        c += [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1), SIMD3(1, 1, 0), SIMD3(0, 1, 1), SIMD3(1, 0, 1),
              SIMD3(0.95, 0.05, 0.02), SIMD3(0.1, 0.92, 0.08), SIMD3(0.04, 0.1, 0.97), SIMD3(0.9, 0.85, 0.02)]
        var s: UInt32 = 12345
        for _ in 0..<200 {
            func next() -> Float { s = s &* 1_664_525 &+ 1_013_904_223; return Float(s >> 8) / Float(1 << 24) }
            c.append(SIMD3(next(), next(), next()))
        }
        return c
    }()

    static func source(_ r: Layer2Renderer, _ colours: [SIMD3<Float>]) -> Layer2Source {
        var px: [UInt16] = []
        for c in colours { px += [UInt16((c.x * 65535).rounded()), UInt16((c.y * 65535).rounded()), UInt16((c.z * 65535).rounded()), 65535] }
        return try! r.source(rgba16: px, width: colours.count, height: 1)
    }
    static func rgb(_ f: [Float]) -> [SIMD3<Float>] { stride(from: 0, to: f.count, by: 4).map { SIMD3(f[$0], f[$0 + 1], f[$0 + 2]) } }
    static func floats(_ r: Layer2Renderer, _ s: Layer2Source, _ a: Adjustments) -> [SIMD3<Float>] { rgb((try? r.floats(s, a)) ?? []) }
    static func codes(_ r: Layer2Renderer, _ s: Layer2Source, _ a: Adjustments) -> [UInt16] {
        let out = r.device.makeBuffer(length: s.bytes, options: .storageModeShared)!
        _ = try? r.apply(s, a, into: out)
        return Array(UnsafeBufferPointer(start: out.contents().bindMemory(to: UInt16.self, capacity: s.width * s.height * 4), count: s.width * s.height * 4))
    }
    static func worst(_ a: [SIMD3<Float>], _ b: [SIMD3<Float>]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        return zip(a, b).map { simd_reduce_max(simd_abs($0 - $1)) }.max() ?? .infinity
    }
    static func edit(_ id: String, _ intensity: Double = 100, base: Adjustments = Adjustments()) -> Adjustments {
        var a = base; a.lut = LUTReference(id: id, name: "t", intensity: intensity); return a
    }

    static let swap = CubeLUT.made(size: 33) { SIMD3($0.z, $0.y, $0.x) }
    static let halfSat = CubeLUT.made(size: 33) { c in
        let l = simd_dot(c, SIMD3(0.2126, 0.7152, 0.0722)); return SIMD3(repeating: l) + (c - SIMD3(repeating: l)) * 0.5
    }

    // MARK: the checks the mutations must break

    static func kernelChecks(_ r: Layer2Renderer) {
        expect(LUTEncoding(rawValue: "lookAdobe") != nil, "Look tables require explicit interpolation and colour semantics")
        let src = source(r, card)
        let plain = floats(r, src, Adjustments())
        let plainCodes = codes(r, src, Adjustments())
        // The identity, at every size, encoding and intensity: the picture as it was.
        for n in [2, 17, 33, 65] {
            let id = CubeLUT.identity(size: n)
            for e in LUTEncoding.cubeChoices {
                LUTRegistry.shared.register(id, encoding: e)
                for k in [30.0, 50.0, 100.0] {
                    let got = floats(r, src, edit(id.id, k))
                    let w = worst(got, plain)
                    let c = codes(r, src, edit(id.id, k))
                    let codeWorst = zip(c, plainCodes).map { abs(Int($0) - Int($1)) }.max() ?? 99
                    expect(w < 3e-5 && codeWorst <= 1, "identity \(n)³ under \(e.title) at \(Int(k)) %: the picture as it was (worst \(w), \(codeWorst) codes)")
                }
            }
        }
        // Past 0…1 (what the pass carries unclamped): exposure +2 pushes the card's top over 1; the identity still is.
        var bright = Adjustments(); bright.exposure = 2; bright.saturation = 60
        LUTRegistry.shared.register(CubeLUT.identity(size: 17), encoding: .srgb)
        let over = floats(r, src, bright)
        expect(over.contains { simd_reduce_max($0) > 1.05 }, "the bright card carries values past 1")
        expect(worst(floats(r, src, edit(CubeLUT.identity(size: 17).id, base: bright)), over) < 5e-5, "the identity under sRGB past 0…1: as it was")

        // Known tables: the GPU against the step in Swift, on what the pass made before it (the LUT is the last step).
        for (name, table) in [("R and B swapped", swap), ("saturation halved", halfSat)] {
            for e in LUTEncoding.allCases {
                let id = LUTRegistry.shared.register(table, encoding: e)
                for (k, base) in [(100.0, Adjustments()), (50.0, Adjustments()), (100.0, bright)] {
                    let before = floats(r, src, base)
                    let u = Layer2LUT.uniforms(size: table.size, domainMin: table.domainMin, domainMax: table.domainMax, encoding: e, intensity: k / 100)
                    let want = before.map { Layer2LUT.apply($0, table: table, u) }
                    let got = floats(r, src, edit(id, k, base: base))
                    let w = worst(got, want)
                    expect(w < 2e-4, "\(name) under \(e.title) at \(Int(k)) %\(base == bright ? ", after Light and Colour" : ""): the table's own arithmetic (worst \(w))")
                    expect(worst(got, before) > 0.02, "\(name) under \(e.title): it moves the picture")
                }
            }
        }
        // A nonlinear cube distinguishes tetrahedral interpolation from trilinear.
        // Red at (0.6,0.3,0.2) is min(x,y,z), not x*y*z. The profile's base amount
        // multiplies the slider before decoding back into linear P3.
        let cross = CubeLUT.made(size: 2) { p in SIMD3(p.x * p.y * p.z, p.y, p.z) }
        expect(abs(cross.lookup([0.6, 0.3, 0.2], tetrahedral: true).x - 0.2) < 1e-6, "Look tetrahedron")
        for mode in [LUTEncoding.lookSRGB, .lookAdobe, .lookAdobeExtended, .lookSRGBExtended, .lookProPhoto] {
            let table = CubeLUT(size: 2, values: cross.values, look: mode, amount: 0.45)
            let id = LUTRegistry.shared.register(table, encoding: mode)
            let block = Layer2LUT.uniforms(size: 2, domainMin: .zero, domainMax: .one,
                                            encoding: mode, intensity: 0.75, amount: 0.45)
            let want = plain.map { Layer2LUT.apply($0, table: table, block) }
            let got = floats(r, src, edit(id, 75))
            expect(worst(got, want) < 2e-4, "Look interpolation and amount, \(mode.rawValue)")
        }
        // In Display P3 a swap is exact: the pixel's own B, G, R.
        let id = LUTRegistry.shared.register(swap, encoding: .displayP3)
        let swapped = floats(r, src, edit(id))
        expect(worst(swapped, plain.map { SIMD3($0.z, $0.y, $0.x) }) < 2e-5, "R and B swapped under Display P3: exactly B, G, R")
    }

    // MARK: by count

    static func disabled(_ r: Layer2Renderer) {
        let src = source(r, card)
        let table = CubeLUT.made(size: 17) { SIMD3($0.z, $0.x, $0.y) }
        let id = LUTRegistry.shared.register(table, encoding: .srgb)
        let plain = (try? r.floats(src, Adjustments())) ?? []
        let start = Layer2LUT.counts
        var off = edit(id); off.lut?.on = false
        let zero = edit(id, 0)
        let missing = edit(String(repeating: "f", count: 32))
        var layerOff = edit(id); layerOff.enabled = false
        var none = Adjustments(); none.exposure = 0
        for (name, a) in [("no LUT", none), ("off", off), ("0 %", zero), ("a missing asset", missing), ("Layer 2 off", layerOff)] {
            let got = (try? r.floats(src, a)) ?? []
            let want = a.enabled ? plain : ((try? r.floats(src, Adjustments(enabled: false))) ?? [])
            _ = codes(r, src, a)
            _ = try? r.histogram(src, a)
            expect(got == want && !got.isEmpty, "\(name): the picture today's to the bit")
            expect(Layer2LUT.counts.bound == start.bound && Layer2LUT.counts.variants == start.variants,
                   "\(name): no table bound, no LUT variant made (\(Layer2LUT.counts))")
        }
        expect(start.variants == 0, "nothing before a LUT is drawn made a LUT variant")
        _ = try? r.floats(src, edit(id))
        expect(Layer2LUT.counts.bound == start.bound + 1 && Layer2LUT.counts.variants == start.variants + 1,
               "on: one table bound, one variant made (\(Layer2LUT.counts))")
        _ = try? r.floats(src, edit(id))
        expect(Layer2LUT.counts.variants == start.variants + 1, "and the variant is made once")
    }

    static func oncePerAsset(_ r: Layer2Renderer) async {
        let src = source(r, card)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("layer2-lut-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let table = CubeLUT.made(size: 65) { SIMD3(1 - $0.x, $0.y, $0.z * $0.z) }
        let file = folder.appendingPathComponent(LUTFiles.tableName(table.id))
        try! table.normalisedBytes.write(to: file)
        let registry = LUTRegistry.shared
        registry.set([table.id: .init(encoding: .srgb, file: file)])
        LUTTableCache.shared.drop()
        let start = Layer2LUT.counts
        let want = (try? r.floats(src, edit(table.id))) ?? []
        for _ in 0..<9 { expect((try? r.floats(src, edit(table.id))) == want, "every pass the same picture") }
        expect(Layer2LUT.counts.reads == start.reads + 1 && Layer2LUT.counts.uploads == start.uploads + 1,
               "ten passes: the copy read once, uploaded once (\(Layer2LUT.counts.reads - start.reads), \(Layer2LUT.counts.uploads - start.uploads))")
        expect(LUTTableCache.shared.held.bytes >= 65 * 65 * 65 * 12, "a 65³ table on the GPU: \(LUTTableCache.shared.held.bytes) bytes held")
        LUTTableCache.shared.drop()          // memory pressure
        expect((try? r.floats(src, edit(table.id))) == want && Layer2LUT.counts.reads == start.reads + 2,
               "after memory pressure the next pass reads it again, the same picture")
        // A damaged copy: drawn without it, never with a table that is not the one named.
        var bytes = table.normalisedBytes; bytes[999] ^= 0x10
        try! bytes.write(to: file)
        LUTTableCache.shared.drop(); registry.set([table.id: .init(encoding: .srgb, file: file)])
        let bound = Layer2LUT.counts.bound
        expect((try? r.floats(src, edit(table.id))) == (try? r.floats(src, Adjustments())) && Layer2LUT.counts.bound == bound,
               "a damaged copy: the picture without the LUT, nothing bound")
        try? FileManager.default.removeItem(at: file)
        LUTTableCache.shared.drop(); registry.set([table.id: .init(encoding: .srgb, file: file)])
        expect((try? r.floats(src, edit(table.id))) == (try? r.floats(src, Adjustments())), "a copy gone from disk: the picture without it, no crash")
        registry.set([:])
    }

    static func inFlight(_ r: Layer2Renderer) {
        let src = source(r, card)
        let a = LUTRegistry.shared.register(swap, encoding: .srgb), b = LUTRegistry.shared.register(halfSat, encoding: .rec709)
        let wantA = (try? r.floats(src, edit(a))) ?? [], wantB = (try? r.floats(src, edit(b))) ?? []
        let lock = NSLock()
        var wrong = 0
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            let id = i % 2 == 0 ? a : b
            let got = (try? r.floats(src, edit(id))) ?? []
            if got != (i % 2 == 0 ? wantA : wantB) { lock.lock(); wrong += 1; lock.unlock() }
        }
        expect(wrong == 0 && wantA != wantB, "64 passes in flight, two LUTs alternating: each picture its own LUT's (\(wrong) wrong)")
    }

    // MARK: the local pass

    static func plane(_ device: MTLDevice, _ w: Int, _ h: Int, _ v: UInt16) -> MaskPlane {
        let p = [UInt16](repeating: v, count: w * h)
        return MaskPlane(buffer: device.makeBuffer(bytes: p, length: p.count * 2, options: .storageModeShared)!, width: w, height: h, key: "lut-\(v)")
    }

    static func local(_ device: MTLDevice) async {
        guard let r = try? Layer2Renderer(device: device) else { expect(false, "a renderer"); return }
        let src = source(r, card)
        let id = LUTRegistry.shared.register(swap, encoding: .srgb)
        // A full-coverage 成片 layer of exposure +0.5 over a neutral whole: the local pass is the whole picture's at +0.5.
        let full = plane(device, 64, 64, 65535)
        var d = [Float](repeating: 0, count: 11); d[0] = 0.5
        let layers = FinishedLayers(layers: [.init(layer: LocalLayer(stage: .finished), planeKey: full.key, deltas: d, coverage: 1)],
                                    source: PixelSize(width: 100, height: 100), toSource: .identity)
        let a = edit(id)
        let pass = Layer2LocalPass(layers, planes: [full], adjustments: a, matrix: .identity)
        let localLUT = rgb((try? r.floats(src, a, local: pass)) ?? [])
        let localPlain = rgb((try? r.floats(src, Adjustments(), local: Layer2LocalPass(layers, planes: [full], adjustments: Adjustments(), matrix: .identity))) ?? [])
        var whole = a; whole.exposure = 0.5
        let global = floats(r, src, whole)
        let u = Layer2LUT.uniforms(size: swap.size, domainMin: swap.domainMin, domainMax: swap.domainMax, encoding: .srgb, intensity: 1)
        expect(worst(localLUT, localPlain.map { Layer2LUT.apply($0, table: swap, u) }) < 2e-4,
               "a masked adjustment and a LUT: the LUT after the layer's exposure, on the whole frame alike")
        expect(worst(localLUT, global) < 2e-5, "a full layer of +0.5 and the LUT: the whole picture's +0.5 and the LUT")
        // Half the frame masked: the LUT still on all of it (its colour after the layer's, where the layer reaches).
        let half = plane(device, 64, 64, 0)
        let none = rgb((try? r.floats(src, a, local: Layer2LocalPass(layers, planes: [half], adjustments: a, matrix: .identity))) ?? [])
        expect(worst(none, floats(r, src, a)) < 2e-5, "a layer that reaches nowhere: the LUT on the picture as it was")
    }

    static func histogram(_ r: Layer2Renderer) {
        let red = source(r, Array(repeating: SIMD3(1, 0, 0), count: 400))
        let id = LUTRegistry.shared.register(swap, encoding: .displayP3)
        guard let (h, _) = try? r.histogram(red, edit(id)), let (h0, _) = try? r.histogram(red, Adjustments(exposure: 0)) else {
            expect(false, "the histogram"); return
        }
        expect(h.counts[512 + 255] > 0 && h.counts[255] == 0 && h0.counts[255] > 0, "the histogram counts the picture as the LUT draws it: red is blue")
    }

    static func hdr() {
        var e = FrameEdit()
        e.adjustments.lut = LUTReference(id: swap.id, name: "Swap")
        e.hdrChoice = false
        expect(e.drawnAdjustments.lut != nil, "HDR off: the LUT is drawn")
        e.hdrChoice = true
        if #available(macOS 15.0, *) {
            expect(e.drawnAdjustments.lut == nil && e.adjustments.lut != nil, "HDR on: not applied to the picture, kept in the edit")
        }
        e.setAppliesFilm(false)
        expect(e.drawnAdjustments.lut != nil, "HDR on with the film off (no HDR picture): the LUT is drawn")
    }

    static func layout() {
        expect(MemoryLayout<Layer2LUTUniforms>.stride == 160 && MemoryLayout<Layer2LUTUniforms>.offset(of: \.n) == 144
               && MemoryLayout<Layer2LUTUniforms>.offset(of: \.intensity) == 156, "the block is laid out as the kernel's (160 bytes)")
        expect(Layer2Renderer.lutIndex == 14, "the table at 14 and the block at 15, after the local planes (6–13)")
    }

    // MARK: --measure

    static func measure(_ device: MTLDevice) async {
        guard let r = try? Layer2Renderer(device: device) else { return }
        var load = [Double](repeating: 0, count: 3); getloadavg(&load, 3)
        print("load \(String(format: "%.2f %.2f %.2f", load[0], load[1], load[2])), \(ProcessInfo.processInfo.activeProcessorCount) cores")
        for (name, w, h) in [("preview 2400×1600", 2400, 1600), ("45 MP 8256×5504", 8256, 5504)] {
            let px = [UInt16](unsafeUninitializedCapacity: w * h * 4) { b, n in
                for i in 0..<(w * h * 4) { b[i] = UInt16(truncatingIfNeeded: i &* 2_654_435_761 >> 11) }; n = w * h * 4
            }
            guard let src = try? r.source(rgba16: px, width: w, height: h),
                  let out = device.makeBuffer(length: src.bytes, options: .storageModeShared) else { print("no memory for \(name)"); continue }
            var base = Adjustments(); base.contrast = 10
            for n in [17, 33, 65] {
                let t = CubeLUT.made(size: n) { SIMD3($0.z, $0.y, $0.x) }
                let id = LUTRegistry.shared.register(t, encoding: .srgb)
                _ = try? r.apply(src, edit(id, base: base), into: out)      // warm: variant and upload
                var off: [Double] = [], on: [Double] = []
                for _ in 0..<7 {                                            // interleaved
                    off.append((try? r.apply(src, base, into: out)) ?? 0)
                    on.append((try? r.apply(src, edit(id, base: base), into: out)) ?? 0)
                }
                func med(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
                print("\(name) \(n)³: Layer 2 \(String(format: "%.2f", med(off))) ms, with the LUT \(String(format: "%.2f", med(on))) ms (+\(String(format: "%.2f", med(on) - med(off))) ms GPU), table \(t.bytes) bytes")
            }
        }
    }
}

extension Adjustments { init(exposure: Double) { self.init(); self.exposure = exposure } }
