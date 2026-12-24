//  FilmPlate.swift — what prints on the film, round and over a digital picture (Apply Film Emulation off).
//
//  The owner, 2026-12-23: "应用胶片模拟 on / off 不影响边框打印，只影响胶片颜色，模糊和颗粒添加是否加入". So with the switch
//  off the picture is Apple's own decode (`DigitalDecode`) and the film edge, the date back and the light leak are still
//  the chosen stock's own, made by the engine:
//
//  - **The plate**: the engine develops **a black frame** of the gate's size under the frame's own wire: the rebate, the
//    edge print, the numbers, the holes, a date between frames, in the stock's and the paper's colours, with its grain.
//    Nothing outside the gate reads the picture but the light that spills over the gate's edge from it (halation, the
//    bevel's flare: the film's blur, which is off), so the plate is the film-on render's to the grain there, and it does
//    not move with the exposure or the meter. The wire is stripped of what only acts on a picture (`plain`).
//  - **The light**: where something is exposed inside the gate too (a date in the frame, a leak, edge fog; 135 Full
//    Width's edge print), a second render of the same session with no grain and no glare. What it holds over the bare
//    film's black (`Plates.black`, a small render of its own) is that light as the print shows it, and it is laid over the
//    digital picture as light: 1 - (1 - picture)(1 - light), in linear, which over a black picture is the film's own.
//  - **The gate** (`gateRows`): the picture through the engine's own opening — its place from the engine's reply
//    (`spk_overscan_geometry`), its shape (radii, ears, nicks, wobble, roughness, penumbra) from `FilmLayout`, the port of
//    the engine's layout, in the kernel's own formulas (`overscan.metal`'s `gate_sdf`, `penumbra`, `perf_sdf`, `film_alpha`).
//    The film lies a hair off square, so the picture is resampled once, as the engine resamples it — by a cubic here.
//    Where the reply and the port disagree the reply's rectangle is used, square, and the log says so.
//
//  Everything is in the engine's result's encoding (ProPhoto, ROMM, 16 bits), mixed in linear light, and handed on as a
//  film's result is: the canvas, a kept develop, the zoom, an export and the Light Table take one picture.
//  A half-frame pair and a double are pieces of film whatever the switch says, and never come here.

import CoreGraphics
import Foundation

enum FilmPlate {
    /// Moved whenever the way a plate is made or laid changes: in the develop's stamp.
    static let version = "plate.1"

    /// What the engine is asked for, captured with the job.
    struct Ask: Sendable {
        var wire: [String: ParamValue]
        /// The frame laid in the gate, in pixels: the host's cut of the decode (`FrameEdit.hostCut`).
        var frame: PixelSize

        var hasEdge: Bool { wire["overscan_active"] == .bool(true) }
        /// Something is exposed inside the gate beside the picture.
        var hasLight: Bool {
            func on(_ name: String) -> Bool { (wire[name]?.doubleValue ?? 0) > 0 }
            return FilmPlate.lightsPicture(wire) || (hasEdge && (on("overscan_fog") || on("overscan_leaks")
                || wire["overscan_format"] == .string(FilmEdgeFormat.sprocket135.rawValue)))
        }
        /// The plate as a word: its place among kept plates, and in the stamp.
        var word: String { FilmPlate.word(wire) }
        var key: String { word + "|\(frame.width)x\(frame.height)" }
    }

    static func word(_ wire: [String: ParamValue]) -> String {
        version + "|" + wire.keys.sorted().map { "\($0)=\(wire[$0]?.description ?? "")" }.joined(separator: ";")
    }

    /// A date or a leak: drawn on a bare frame too.
    static func lightsPicture(_ wire: [String: ParamValue]) -> Bool {
        if wire["date_imprint_active"] == .bool(true) || (wire["leak_edge"]?.doubleValue ?? 0) > 0 { return true }
        guard let kind = wire["leak_kind"] else { return false }
        return kind != .string(LeakKind.off.rawValue)
    }
    /// Whether this wire prints anything with no picture in it.
    static func prints(_ wire: [String: ParamValue]) -> Bool { wire["overscan_active"] == .bool(true) || lightsPicture(wire) }

    /// The frame's wire for a black frame: no meter, no cut (the host's), and nothing that only acts on a picture — so
    /// none of those moves the plate, its stamp or its place among kept ones.
    static func plain(_ wire: [String: ParamValue]) -> [String: ParamValue] {
        var out = wire
        for name in wire.keys where name.hasPrefix("lens_") || name.hasPrefix("diffusion_filter_") || name.hasPrefix("scene_") {
            out[name] = nil
        }
        for field in Geometry.default.wire { out[field.name] = field.value }
        out["auto_exposure"] = .bool(false)
        out["exposure_compensation_ev"] = .double(0)
        return out
    }
    /// The light's session, from the plate's: no grain and no glare.
    static let quiet: [String: ParamValue] = ["grain_active": .bool(false), "glare_active": .bool(false)]
    /// The bare film's: nothing exposed on it at all.
    static func bare(_ wire: [String: ParamValue]) -> [String: ParamValue] {
        var out = wire.filter { !$0.key.hasPrefix("overscan_") && !$0.key.hasPrefix("date_imprint_") && !$0.key.hasPrefix("leak_") }
        out["overscan_active"] = .bool(false)
        out["date_imprint_active"] = .bool(false)
        return out.merging(quiet) { $1 }
    }

    // MARK: the gate

    /// The layout the engine makes of a frame this large under this wire, by the port (no edge print: only the gate and
    /// the holes are read). Nil without a film edge, or where the engine would refuse the frame.
    static func geometry(_ wire: [String: ParamValue], frame: PixelSize) -> FilmGeometry? {
        func text(_ name: String) -> String { if case .string(let s)? = wire[name] { s } else { "" } }
        func whole(_ name: String) -> Int { Int(wire[name]?.doubleValue ?? 0) }
        guard wire["overscan_active"] == .bool(true), let format = FilmEdgeFormat(rawValue: text("overscan_format")) else { return nil }
        var r = FilmEdgeRequest()
        r.format = format
        r.mode = FilmEdgeView(rawValue: text("overscan_mode")) ?? .strip
        r.gate = FilmEdgeGate(rawValue: text("overscan_gate")) ?? .auto
        r.cameraSeed = whole("overscan_camera_seed")
        r.frameSeed = whole("overscan_frame_seed")
        r.fNumber = wire["overscan_f_number"]?.doubleValue ?? 0
        r.perforation = FilmEdgePerforation(rawValue: text("overscan_perforation")) ?? .none
        r.frame = frame
        r.turn = format.runsDown(frame: frame) ? 1 : 0      // the engine's own way up: the host's half turn comes after
        return FilmLayout.layout(r)
    }

    /// The engine's gate on its canvas: its corners in pixels, in the film's order (s0,t0), (s1,t0), (s1,t1), (s0,t1).
    static func corners(_ json: String?, canvas: PixelSize) -> [CGPoint]? {
        guard let json, let reply = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              reply["valid"] as? Bool == true, let gates = reply["gates"] as? [[NSNumber]], let g = gates.first, g.count == 8 else { return nil }
        return (0..<4).map { CGPoint(x: g[2 * $0].doubleValue * Double(canvas.width), y: g[2 * $0 + 1].doubleValue * Double(canvas.height)) }
    }

    /// How far the port's gate is from the engine's, in pixels.
    static func drift(_ g: FilmGeometry, _ corners: [CGPoint]) -> Double {
        let m = g.filmToCanvas, s = [g.gateS0, g.gateS0 + g.gateAlong], t = [g.gateT0, g.gateT0 + g.gateAcross]
        let own = [(s[0], t[0]), (s[1], t[0]), (s[1], t[1]), (s[0], t[1])].map { CGPoint(x: $0.0, y: $0.1).applying(m) }
        return zip(own, corners).map { hypot(Double($0.x) / g.px - Double($1.x), Double($0.y) / g.px - Double($1.y)) }.max() ?? 0
    }

    /// The kernel's numbers, in `source`'s order. `corners` nil: no film edge, the canvas is the frame.
    static func rows(_ g: FilmGeometry?, corners: [CGPoint]?, frame: PixelSize, canvas: PixelSize, exact: Bool) -> [Float] {
        var p = [Double](repeating: 0, count: 160)
        p[0] = Double(canvas.width); p[1] = Double(canvas.height); p[2] = Double(frame.width); p[3] = Double(frame.height)
        guard let g, let c = corners else { return p.map(Float.init) }
        // The canvas's pixels to film millimetres, from the engine's own corners.
        let ax = Double(c[1].x - c[0].x) / g.gateAlong, ay = Double(c[1].y - c[0].y) / g.gateAlong
        let bx = Double(c[3].x - c[0].x) / g.gateAcross, by = Double(c[3].y - c[0].y) / g.gateAcross
        let det = ax * by - bx * ay
        p[4] = by / det; p[5] = -bx / det
        p[7] = -ay / det; p[8] = ax / det
        p[6] = g.gateS0 - (p[4] * Double(c[0].x) + p[5] * Double(c[0].y))
        p[9] = g.gateT0 - (p[7] * Double(c[0].x) + p[8] * Double(c[0].y))
        p[10] = g.px; p[11] = g.vertical ? 1 : 0
        p[12] = g.gateS0; p[13] = g.gateT0; p[14] = g.gateAlong; p[15] = g.gateAcross; p[16] = g.penumbra
        p[129] = g.neighbourPrev; p[130] = g.neighbourNext; p[131] = g.filmW
        guard exact else { return p.map(Float.init) }
        for i in 0..<12 { p[17 + i] = g.wobbleA[i]; p[29 + i] = g.wobblePhase[i] }
        for i in 0..<4 { p[41 + i] = g.gateR[i] }
        p[45] = Double(min(g.quads.count, 8))
        for (k, q) in g.quads.prefix(8).enumerated() {
            for j in 0..<8 { p[46 + 10 * k + j] = q.pts[j] }
            p[46 + 10 * k + 8] = q.round; p[46 + 10 * k + 9] = q.sign
        }
        p[126] = g.roughAmp; p[127] = g.roughPeriod; p[128] = Double(g.roughSeed)
        let cine = EngineGauges.cine(g.request.format)
        p[132] = g.holed ? 1 : 0; p[133] = g.perf.pitch; p[134] = g.perf.along; p[135] = g.perf.across; p[136] = g.perf.edge
        p[137] = g.perf.radius; p[138] = g.perfPhase; p[139] = Double(g.perfSeed); p[140] = g.perfDT
        p[141] = Double(g.perfShape); p[142] = Double(g.perfRows)
        p[143] = cine?.rMin ?? 0; p[144] = cine?.rMax ?? 0; p[145] = cine?.jit ?? 0
        return p.map(Float.init)
    }
}

#if SPK_ENGINE
import Metal
import os

extension FilmPlate {
    #if DEBUG
    /// How many pictures were laid in the engine's bare rectangle, the port's gate elsewhere (`MacFilmOffCheck`: none).
    nonisolated(unsafe) static var drifted = 0
    #endif

    /// What the engine made of an ask (`SpkEngine.platesOnQueue`).
    struct Plates {
        var edge: RenderedPixels?
        var light: RenderedPixels?
        /// The bare film as the light's render shows it, linear.
        var black = [Float](repeating: 0, count: 3)
        var geometry: String?
        var bytes: Int { [edge, light].compactMap { $0 }.reduce(0) { $0 + $1.rowStridePixels * $1.size.height * 8 } }
    }

    /// ROMM's curve off, a 16-bit code to linear.
    static func linear(_ code: UInt16) -> Double {
        let v = Double(code) / 65535
        return v < 16.0 / 512 ? v / 16 : pow(v, 1.8)
    }

    /// The digital picture laid under the plates, one kernel, compiled at run time with safe math as every kernel of the
    /// app's is (no .metal file may be in the target).
    final class Composer {
        private let device: MTLDevice
        private let queue: MTLCommandQueue
        private let pipeline: MTLComputePipelineState
        private let none: MTLTexture
        private let log = Logger(subsystem: "com.spektralab.mac", category: "engine")

        init(device: MTLDevice) throws {
            self.device = device
            let options = MTLCompileOptions()
            if #available(iOS 18.0, macCatalyst 18.0, *) {
                options.mathMode = .safe
                options.mathFloatingPointFunctions = .precise
            } else {
                options.fastMathEnabled = false
            }
            let one = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: 1, height: 1, mipmapped: false)
            guard let queue = device.makeCommandQueue(), let none = device.makeTexture(descriptor: one),
                  let function = try device.makeLibrary(source: FilmPlate.source, options: options).makeFunction(name: "spkFilmPlate") else {
                throw EngineError.failed("the film plate's kernel could not be made")
            }
            self.queue = queue; self.none = none
            pipeline = try device.makeComputePipelineState(function: function)
        }

        /// `picture` (`ask.frame`, or the whole canvas without a film edge) in its film.
        func lay(_ picture: RenderedPixels, under plates: Plates, ask: Ask) throws -> RenderedPixels {
            let canvas = plates.edge?.size ?? picture.size
            var rows: [Float]
            if plates.edge != nil {
                guard let g = FilmPlate.geometry(ask.wire, frame: picture.size),
                      let corners = FilmPlate.corners(plates.geometry, canvas: canvas) else {
                    throw EngineError.failed("the engine did not say where the film's gate is")
                }
                let drift = FilmPlate.drift(g, corners)
                if drift > 0.5 {
                    #if DEBUG
                    FilmPlate.drifted += 1
                    #endif
                    log.fault("the film edge's port is \(drift, format: .fixed(precision: 2)) px off the engine's gate: laid in the engine's rectangle")
                }
                rows = FilmPlate.rows(g, corners: corners, frame: picture.size, canvas: canvas, exact: drift <= 0.5)
            } else {
                rows = FilmPlate.rows(nil, corners: nil, frame: picture.size, canvas: canvas, exact: true)
            }
            if let light = plates.light, light.size != canvas { throw EngineError.failed("the film's light is not its canvas's size") }
            rows[146] = plates.edge == nil ? 0 : 1
            rows[147] = plates.light == nil ? 0 : 1
            for c in 0..<3 { rows[148 + c] = plates.black[c] }

            let align = max(1, device.minimumLinearTextureAlignment(for: .rgba16Unorm))
            let rowBytes = (canvas.width * 8 + align - 1) / align * align
            rows[151] = Float(rowBytes / 8)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: canvas.width, height: canvas.height, mipmapped: false)
            d.storageMode = .shared
            d.usage = [.shaderRead]
            guard let out = device.makeBuffer(length: rowBytes * canvas.height, options: .storageModeShared),
                  let texture = out.makeTexture(descriptor: d, offset: 0, bytesPerRow: rowBytes),
                  let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
                throw EngineError.resource("no \((rowBytes * canvas.height) >> 20) MB to lay the picture in its film")
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(picture.texture, index: 0)
            encoder.setTexture(plates.edge?.texture ?? none, index: 1)
            encoder.setTexture(plates.light?.texture ?? none, index: 2)
            encoder.setBytes(&rows, length: rows.count * 4, index: 0)
            encoder.setBuffer(out, offset: 0, index: 1)
            encoder.dispatchThreads(MTLSize(width: canvas.width, height: canvas.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth,
                                                                   height: max(1, pipeline.maxTotalThreadsPerThreadgroup / pipeline.threadExecutionWidth), depth: 1))
            encoder.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            if let error = commands.error { throw EngineError.failed("the picture could not be laid in its film: \(error.localizedDescription)") }
            return RenderedPixels(texture: texture, rgba16: UnsafePointer(out.contents().assumingMemoryBound(to: UInt16.self)),
                                  size: canvas, rowStridePixels: rowBytes / 8, keep: out)
        }
    }

    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    enum : uint {
        CW = 0, CH, FW, FH, M0 = 4, PX = 10, VERTICAL, GS0, GT0, GW, GH, PENUMBRA,
        WOB_A = 17, WOB_PH = 29, GATE_R = 41, N_Q = 45, Q0 = 46, ROUGH_AMP = 126, ROUGH_PERIOD, ROUGH_SEED,
        NB_PREV = 129, NB_NEXT, FILM_W, HOLED, PITCH, ALONG, ACROSS, EDGE, RADIUS, PHASE, PERF_SEED, PERF_DT, SHAPE, ROWS,
        R_MIN, R_MAX, JIT, HAS_EDGE = 146, HAS_LIGHT, BLACK = 148, STRIDE = 151
    };

    // overscan.metal's, statement for statement: its hash, noise, quads, gate, penumbra and holes.
    static uint hash_u(uint x) {
        x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
        return x;
    }
    static float hash_f(int i, uint seed) { return float(hash_u(uint(i) * 0x9E3779B9u ^ seed)) * (1.0f / 4294967295.0f); }
    static float value_noise(float x, uint seed) {
        const float i0 = floor(x), f = x - i0;
        const float w = f * f * (3.0f - 2.0f * f);
        return mix(hash_f(int(i0), seed), hash_f(int(i0) + 1, seed), w);
    }
    static float sd_quad(float2 p, constant float* q) {
        float2 v[4] = {float2(q[0], q[1]), float2(q[2], q[3]), float2(q[4], q[5]), float2(q[6], q[7])};
        float d = dot(p - v[0], p - v[0]);
        float sgn = 1.0f;
        for (uint i = 0u, j = 3u; i < 4u; j = i, ++i) {
            const float2 e = v[j] - v[i], w = p - v[i];
            const float ee = dot(e, e);
            if (ee < 1e-12f) continue;
            const float2 b = w - e * clamp(dot(w, e) / ee, 0.0f, 1.0f);
            d = min(d, dot(b, b));
            const bool c0 = p.y >= v[i].y, c1 = p.y < v[j].y, c2 = e.x * w.y > e.y * w.x;
            if ((c0 && c1 && c2) || (!c0 && !c1 && !c2)) sgn = -sgn;
        }
        return sgn * sqrt(d);
    }
    static float gate_sdf(float2 st, constant float* P) {
        const float hw = 0.5f * P[GW], hh = 0.5f * P[GH];
        const float ds = st.x - (P[GS0] + hw), dt = st.y - (P[GT0] + hh);
        const float r = ds > 0.0f ? (dt > 0.0f ? P[GATE_R + 2u] : P[GATE_R + 1u])
                                  : (dt > 0.0f ? P[GATE_R + 3u] : P[GATE_R + 0u]);
        const float qs = fabs(ds) - (hw - r), qt = fabs(dt) - (hh - r);
        float d = length(max(float2(qs, qt), 0.0f)) + min(max(qs, qt), 0.0f) - r;
        uint side; float along, len;
        if (qs > qt) { side = ds > 0.0f ? 1u : 3u; along = dt + hh; len = 2.0f * hh; }
        else         { side = dt > 0.0f ? 2u : 0u; along = ds + hw; len = 2.0f * hw; }
        const float u = clamp(along / len, 0.0f, 1.0f);
        float w = 0.0f;
        for (uint k = 0; k < 3u; ++k)
            w += P[WOB_A + side * 3u + k] * sin(float(k + 1u) * M_PI_F * u + P[WOB_PH + side * 3u + k]);
        d -= w * sin(M_PI_F * u);
        const uint nq = uint(P[N_Q]);
        for (uint k = 0; k < nq; ++k) {
            constant float* q = P + Q0 + 10u * k;
            float dq;
            if (fabs(q[9]) > 1.5f) {
                const float2 rr = max(float2(q[2], q[3]), float2(1e-4f));
                dq = (length((st - float2(q[0], q[1])) / rr) - 1.0f) * min(rr.x, rr.y);
            } else {
                dq = sd_quad(st, q) - q[8];
            }
            d = q[9] > 0.0f ? min(d, dq) : max(d, -dq);
        }
        if (P[ROUGH_AMP] > 0.0f) {
            const uint seed = uint(P[ROUGH_SEED]);
            const float per = max(P[ROUGH_PERIOD], 1e-3f);
            d += P[ROUGH_AMP] * (value_noise(st.x / per, seed) + value_noise(st.y / per, seed ^ 0x5bd1e995u) - 1.0f);
        }
        return d;
    }
    static float penumbra(float d, float r) {
        if (r <= 1e-6f) return d < 0.0f ? 1.0f : 0.0f;
        const float u = clamp(-d / r, -1.0f, 1.0f);
        return 0.5f + (u * sqrt(max(1.0f - u * u, 0.0f)) + asin(u)) * (1.0f / M_PI_F);
    }
    static float perf_sdf(float2 st, constant float* P) {
        const float W = P[FILM_W], pitch = P[PITCH], ph = P[PHASE];
        const float k = floor((st.x - ph - 0.5f * P[ALONG]) / pitch + 0.5f);
        const bool top = st.y < 0.5f * W;
        if ((P[ROWS] > 0.5f && P[ROWS] < 1.5f && !top) || (P[ROWS] > 1.5f && top)) return 1.0e3f;
        const uint seed = uint(P[PERF_SEED]);
        const float jit = P[JIT] > 0.0f ? P[JIT] : 1.0f;
        const float rmin = P[R_MIN] > 0.0f ? P[R_MIN] : 0.3f, rmax = P[R_MAX] > 0.0f ? P[R_MAX] : 0.6f;
        const uint hole = hash_u(uint(int(k) * 2 + (top ? 0 : 1)) * 0x9E3779B9u ^ seed);
        const int h = int(hole & 0xFFFFu);
        const float j0 = hash_f(h, seed ^ 0x1u) - 0.5f, j1 = hash_f(h, seed ^ 0x2u) - 0.5f;
        const float j2 = hash_f(h, seed ^ 0x3u) - 0.5f, j3 = hash_f(h, seed ^ 0x4u) - 0.5f;
        const float j4 = hash_f(h, seed ^ 0x5u) - 0.5f;
        const float wa = P[ALONG] + 0.016f * jit * j2, hc = P[ACROSS] + 0.016f * jit * j3;
        const float r = clamp(P[RADIUS] + 0.08f * jit * j4, rmin, rmax);
        const float sc = ph + k * pitch + 0.5f * P[ALONG] + 0.020f * jit * j0;
        const float tc = (top ? P[EDGE] + 0.5f * P[ACROSS] : W - P[EDGE] - 0.5f * P[ACROSS]) + 0.024f * jit * j1 + P[PERF_DT];
        float d;
        if (P[SHAPE] > 0.5f) {
            const float2 pd = float2(st.x - sc, st.y - tc);
            d = max(length(pd) - (0.5f * hc - r), fabs(pd.x) - (0.5f * wa - r)) - r;
        } else {
            const float2 q = fabs(float2(st.x - sc, st.y - tc)) - float2(0.5f * wa - r, 0.5f * hc - r);
            d = length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r;
        }
        const float rough = 0.001f + 0.003f * hash_f(h, seed ^ 0x6u);
        d += rough * (value_noise(st.x / 0.05f, seed ^ 0x77u) + value_noise(st.y / 0.05f, seed ^ 0x99u) - 1.0f) * 2.0f;
        if (hash_f(h, seed ^ 0x7u) < 0.25f) {
            const float ang = 6.2831853f * hash_f(h, seed ^ 0x8u);
            const float2 pb = float2(sc, tc) + float2(cos(ang) * 0.5f * wa, sin(ang) * 0.5f * hc);
            const float sig = 0.020f + 0.030f * hash_f(h, seed ^ 0x9u);
            const float amp = (hash_f(h, seed ^ 0xAu) < 0.5f ? -1.0f : 1.0f) * (0.006f + 0.010f * hash_f(h, seed ^ 0xBu));
            d += amp * exp(-dot(st - pb, st - pb) / (sig * sig));
        }
        return d;
    }
    static float erf_as(float x) {
        const float t = 1.0f / (1.0f + 0.3275911f * fabs(x));
        const float y = 1.0f - (((((1.061405429f * t - 1.453152027f) * t) + 1.421413741f) * t - 0.284496736f) * t + 0.254829592f) * t * exp(-x * x);
        return x < 0.0f ? -y : y;
    }

    // ROMM RGB's curve (nodes.metal's numbers).
    static float3 decoded(float3 v) { return select(pow(max(v, 0.0f), 1.8f), v / 16.0f, v < 16.0f / 512.0f); }
    static float3 encoded(float3 v) { return select(pow(max(v, 0.0f), 1.0f / 1.8f), v * 16.0f, v < 1.0f / 512.0f); }

    static float4 cubic(float t) {
        const float t2 = t * t, t3 = t2 * t;
        return float4(-0.5f * t3 + t2 - 0.5f * t, 1.5f * t3 - 2.5f * t2 + 1.0f, -1.5f * t3 + 2.0f * t2 + 0.5f * t, 0.5f * t3 - 0.5f * t2);
    }
    // The picture at (fx, fy), pixel centres whole, its edge repeated: a Catmull-Rom cubic, held between the four pixels
    // round the place, so no edge rings.
    static float3 picked(texture2d<float, access::read> t, float fx, float fy) {
        const int w = int(t.get_width()), h = int(t.get_height());
        fx = clamp(fx, 0.0f, float(w - 1)); fy = clamp(fy, 0.0f, float(h - 1));
        const int x0 = int(floor(fx)), y0 = int(floor(fy));
        const float4 cx = cubic(fx - float(x0)), cy = cubic(fy - float(y0));
        float3 sum = 0.0f, lo = 1.0f, hi = 0.0f;
        for (int j = -1; j <= 2; ++j)
            for (int i = -1; i <= 2; ++i) {
                const float3 c = t.read(uint2(clamp(x0 + i, 0, w - 1), clamp(y0 + j, 0, h - 1))).rgb;
                sum += cx[i + 1] * cy[j + 1] * c;
                if (i >= 0 && i <= 1 && j >= 0 && j <= 1) { lo = min(lo, c); hi = max(hi, c); }
            }
        return clamp(sum, lo, hi);
    }

    kernel void spkFilmPlate(texture2d<float, access::read> picture [[texture(0)]],
                             texture2d<float, access::read> edge [[texture(1)]],
                             texture2d<float, access::read> light [[texture(2)]],
                             constant float* P [[buffer(0)]],
                             device ushort4* out [[buffer(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        const uint at = gid.y * uint(P[STRIDE]) + gid.x;
        const bool film = P[HAS_EDGE] > 0.5f;
        float3 c;
        float m = 1.0f;
        if (film) {
            const float3 xy = float3(float(gid.x) + 0.5f, float(gid.y) + 0.5f, 1.0f);
            const float2 st = float2(dot(xy, float3(P[M0], P[M0 + 1], P[M0 + 2])), dot(xy, float3(P[M0 + 3], P[M0 + 4], P[M0 + 5])));
            float2 sg = st;
            if (P[NB_NEXT] > 0.0f) {           // a cine film's neighbours: the same picture one advance either way
                const float mid = P[GS0] + 0.5f * P[GW];
                if (st.x > mid + 0.5f * P[NB_NEXT]) sg.x -= P[NB_NEXT];
                else if (st.x < mid - 0.5f * P[NB_PREV]) sg.x += P[NB_PREV];
            }
            m = penumbra(gate_sdf(sg, P), P[PENUMBRA]);
            const float px = P[PX];
            if (m > 0.0f && P[HOLED] > 0.5f) {
                const float sigma = sqrt(0.017f * 0.017f + 0.0961f * px * px);
                m *= 0.5f + 0.5f * erf_as(perf_sdf(st, P) / (1.41421356f * sigma));
            }
            if (m <= 0.0f) {
                out[at] = ushort4(ushort3(rint(edge.read(gid).rgb * 65535.0f)), 65535);
                return;
            }
            const float fx = P[VERTICAL] < 0.5f ? (sg.x - P[GS0]) / px - 0.5f : (P[GT0] + P[GH] - st.y) / px - 0.5f;
            const float fy = P[VERTICAL] < 0.5f ? (st.y - P[GT0]) / px - 0.5f : (sg.x - P[GS0]) / px - 0.5f;
            c = picked(picture, fx, fy);
        } else {
            c = picture.read(gid).rgb;
        }
        float3 lit = 0.0f;
        if (P[HAS_LIGHT] > 0.5f) {
            // (two codes in ten thousand of light: under it is the render's rounding, and the picture stays its own)
            lit = clamp(decoded(light.read(gid).rgb) - float3(P[BLACK], P[BLACK + 1], P[BLACK + 2]) - 2e-4f, 0.0f, 1.0f);
        }
        if (m < 1.0f || any(lit > 0.0f)) {
            float3 v = decoded(c);
            v = v + lit * (1.0f - v);
            if (film) v = mix(decoded(edge.read(gid).rgb), v, m);
            c = encoded(v);
        }
        out[at] = ushort4(ushort3(rint(clamp(c, 0.0f, 1.0f) * 65535.0f)), 65535);
    }
    """#
}
#endif
