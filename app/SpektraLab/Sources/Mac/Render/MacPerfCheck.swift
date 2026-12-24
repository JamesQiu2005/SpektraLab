//  MacPerfCheck.swift — a debug build's measurement, in the running app, of the waits a person feels in Develop and
//  Edit, and the counts that keep them short (tools/perf_check.sh; docs/prd/2026-11-21-performance.md).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import DIR \
//          --perf-check OUT [--perf-check-parts open,drag,placement,edit,film,zoom,parts,repair,export | step] [--perf-check-timed] [--perf-check-break RULE]
//
//  Driven where the page's own controls act (`OpenFrameSession.began/change/ended`, `beganEdit/moveEdit/endedEdit`,
//  the canvas's own zoom and pan notifications), on copies of the photographs given, under a scratch home and a defaults
//  suite of its own. Each scenario writes a row: when each picture was on the canvas (`TransitionMarks`: the canvas's
//  body with the new picture; Edit's pass landing), what the queue started, decodes, and the process's footprint
//  before, at its highest and settled after (`MemoryProbe.footprint`, the number `footprint -p` prints, every 5 ms from
//  a thread of its own).
//
//  **Counts are checks; times are rows.** A count (develops a held drag shows, develops cancelled part done, full
//  renders an edit asks for, decodes a zoom makes) holds under any load and is what a plain run fails on. The times are
//  graded only with `--perf-check-timed` (`gate.py timing`, a quiet Mac).
//
//  Not in a release build.

#if DEBUG && SPK_ENGINE
import Foundation
import UIKit

@MainActor
enum MacPerfCheck {
    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = MacCheckFolder.index(of: "--perf-check", in: arguments) else { return }
        let out = URL(fileURLWithPath: arguments[i + 1])
        func value(_ flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard arguments.contains("--defaults-suite"), model.defaults !== UserDefaults.standard else {
            print("perf-check: FAIL refused: pass --defaults-suite <name>"); exit(2)
        }
        switch value("--perf-check-break") {
        case nil: break
        case "rest-only": OpenFrameSession.restOnly = true
        case "whole-zoom": FullView.wholeOnly = true
        case "copied-pictures": PictureSurface.off = true
        case "shifted-part": SpkEngine.shiftsParts = true
        case "late-source": FullView.keepsLate = true
        case "published-drag": OpenFrameSession.publishesAll = true
        case "closed-file": FrameDecoder.opensAgain = true
        case "stale-placement": OpenFrameSession.landsPlacement = true
        case "cold-neighbours": MacRenderCache.opensNone = true
        case let b?: print("perf-check: FAIL unknown --perf-check-break \(b)"); exit(2)
        }
        let parts = value("--perf-check-parts").map { Set($0.split(separator: ",").map(String.init)) }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let r = MacHistoryCheck.Report()
            r.prefix = "perf-check"
            print("perf-check: FRONT \(ProcessInfo.processInfo.processIdentifier)")
            try? await Task.sleep(for: .seconds(2))
            await Run(model, r, out: out, parts: parts, timed: arguments.contains("--perf-check-timed")).all()
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let report: [String: Any] = ["steps": r.steps, "failures": r.failures, "checks": r.checks]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("perf-check: \(r.checks) checks, \(r.failures.count) failures")
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    /// The footprint every 5 ms from a thread of its own (the main actor's stalls are part of what is measured).
    final class Footprint: @unchecked Sendable {
        private let lock = NSLock()
        private var high: UInt64 = 0, on = true
        init() {
            let t = Thread { [self] in
                while alive { let f = MemoryProbe.footprint(); lock.lock(); high = max(high, f); lock.unlock(); usleep(5000) }
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
        private var alive: Bool { lock.lock(); defer { lock.unlock() }; return on }
        func mark() { lock.lock(); high = MemoryProbe.footprint(); lock.unlock() }
        var peak: UInt64 { lock.lock(); defer { lock.unlock() }; return high }
        func stop() { lock.lock(); on = false; lock.unlock() }
    }

    /// The display's callbacks the main thread got to: a gap is time the page could not move in.
    @MainActor final class Frames: NSObject {
        private var link: CADisplayLink?
        private(set) var at: [Double] = []
        func start() { at = []; let l = CADisplayLink(target: self, selector: #selector(tick)); l.add(to: .main, forMode: .common); link = l }
        @objc private func tick() { at.append(CACurrentMediaTime()) }
        func stop() -> (count: Int, p95: Double, worst: Double) {
            link?.invalidate(); link = nil
            let g = zip(at.dropFirst(), at).map { ($0 - $1) * 1000 }.sorted()
            return (at.count, pick(g, 0.95), g.last ?? 0)
        }
    }

    nonisolated static func pick(_ sorted: [Double], _ q: Double) -> Double {
        sorted.isEmpty ? -1 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    @MainActor final class Run {
        let m: AppServices, r: MacHistoryCheck.Report, out: URL, parts: Set<String>?, timed: Bool
        let foot = Footprint(), frames = Frames()
        var q: RenderQueue { m.scheduler }
        init(_ m: AppServices, _ r: MacHistoryCheck.Report, out: URL, parts: Set<String>?, timed: Bool) {
            self.m = m; self.r = r; self.out = out; self.parts = parts; self.timed = timed
        }
        func has(_ p: String) -> Bool { parts?.contains(p) ?? true }
        func now() -> Double { CACurrentMediaTime() }
        func mb(_ b: UInt64) -> Int { Int(b >> 20) }
        func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        func load() -> Double { var l = [Double](repeating: 0, count: 3); getloadavg(&l, 3); return r1(l[0]) }

        func until(_ s: Double, every ms: Int = 2, _ done: () -> Bool) async -> Bool {
            let end = now() + s
            while now() < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(ms)) }
            return done()
        }
        /// The queue idle and the footprint's fall arrived.
        func rest(_ s: Double = 1.5) async {
            _ = await until(120, every: 50) { self.q.isIdle && self.m.renderCache.prefetch == nil }
            try? await Task.sleep(for: .seconds(s))
        }
        func jobs(since: Set<UUID>) -> [JobRecord] { q.records.filter { !since.contains($0.jobID) } }
        var seen: Set<UUID> { Set(q.records.map(\.jobID)) }
        func describe(_ js: [JobRecord]) -> String {
            var n: [String: Int] = [:]
            for j in js where j.kind != "stockPreview" { n["\(j.kind) \(j.outcome.hasPrefix("done") ? "done" : "cancelled")", default: 0] += 1 }
            return n.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
        }

        /// One scenario: the footprint before, at its highest and after; the queue's jobs; the main thread's gaps.
        func row(_ name: String, settle: Double = 2.5, _ body: () async -> [String: Any]) async {
            await rest()
            let before = MemoryProbe.footprint(), was = seen
            foot.mark(); TransitionMarks.begin(); frames.start(); FrameDecoder.partTimes = []
            var facts = await body()
            let f = frames.stop(); _ = TransitionMarks.end()
            await rest(settle)
            facts["jobs"] = describe(jobs(since: was))
            facts["render_ms"] = jobs(since: was).filter { $0.kind.hasPrefix("canvas") }.compactMap { $0.measurement.map { r1($0.renderSeconds * 1000) } }.suffix(6).map { $0 }
            // The first job of the act, taken apart: the engine's render, the host's delivery, and the pool it began with.
            if let j = jobs(since: was).first(where: { $0.kind.hasPrefix("canvas") }), let x = j.measurement {
                facts["first_job"] = ["render": r1(x.renderSeconds * 1000), "open": r1(x.openSeconds * 1000), "deliver": r1(x.deliverSeconds * 1000),
                                      "all": r1((j.measuredSeconds ?? 0) * 1000), "idle_pool_mb": Double(mb(x.idlePoolBefore))]
            }
            facts["decode_ms"] = jobs(since: was).compactMap { $0.measurement.flatMap { $0.decodeSeconds > 0 ? r1($0.decodeSeconds * 1000) : nil } }
            facts["foot_mb"] = [mb(before), mb(foot.peak), mb(MemoryProbe.footprint())]
            facts["main_gap_ms"] = [r1(f.p95), r1(f.worst)]
            facts["load"] = load()
            if !FrameDecoder.partTimes.isEmpty { facts["part_decode_ms"] = FrameDecoder.partTimes.map { [r1($0.open), r1($0.pixels)] } }
            facts["part_ms"] = jobs(since: was).filter { $0.kind == JobKind.fullView.rawValue }.compactMap { $0.measurement.map { [r1($0.decodeSeconds * 1000), r1($0.openSeconds * 1000), r1($0.renderSeconds * 1000)] } }
            r.note(name, facts)
        }

        func drewTimes(after t: Double) -> [Double] { TransitionMarks.marks.filter { $0.name == "drew" && $0.at >= t }.map(\.at) }

        func open(_ id: UUID, within s: Double = 60) async -> OpenFrameSession? {
            m.router.toDevelop(id)
            _ = await until(s) { self.m.openSession(id)?.developed != nil }
            return m.openSession(id)
        }

        func all() async {
            defer { foot.stop() }
            let photos = await MacHistoryCheck.photographs(m, atLeast: 1)
            _ = await MacHistoryCheck.until(6, every: 300) { false }
            let all = await MacHistoryCheck.photographs(m, atLeast: photos.count)
            guard let a = all.first else { return r.check(false, "a photograph imported") }
            let b = all.dropFirst().first
            r.note("start", ["photos": all.map { "\($0.fileName) \($0.originalSize.width)x\($0.originalSize.height)" }, "load": load(), "foot_mb": mb(MemoryProbe.footprint())])
            MacDevelopCarry.shared.frames = all.prefix(3).map(\.id)
            m.router.toLibrary()

            // A step to a frame never opened, the page having rested on the one before it.
            if parts?.contains("step") == true, let b {
                _ = await open(a.id)
                await rest()
                _ = await until(8, every: 50) { m.renderCache.openedAhead.contains(b.id) }
                let was = seen
                await row("step to the next, never opened: \(b.fileName)") {
                    let t = now()
                    guard let s = await open(b.id) else { return ["shown": false] }
                    let made = now()
                    _ = await until(5) { !self.drewTimes(after: t).isEmpty && s.developed != nil }
                    return ["developed_ms": r1((made - t) * 1000), "first_picture_ms": r1(((drewTimes(after: t).first ?? 0) - t) * 1000)]
                }
                let job = jobs(since: was).first { $0.kind.hasPrefix("canvas") }
                r.check(job?.measurement?.decodedBy?.hasPrefix("proxy") == true, "the next frame opens from a decode made while the page rested (\(job?.measurement?.decodedBy ?? "no develop"))")
                return
            }

            // 100 % at once on a file whose black level or lens is answered after its first develop (an S1M2's): the part made
            // before the answer goes with the picture it was of.
            if parts?.contains("late") == true {
                guard let s = await open(a.id) else { return r.check(false, "Develop opens \(a.fileName)") }
                func asked() -> String? { m.library.frame(a.id).flatMap { FullRenderJobs.made($0, darkroom: m.darkroom) }?.ask.stamp }
                let first = asked()
                NotificationCenter.default.post(name: MacDriver.zoomHundred, object: true)
                var shown: [String] = []
                _ = await until(12, every: 5) { if let x = s.fullView.shownStamp, shown.last != x { shown.append(x) }; return false }
                await rest()
                let last = asked()
                r.note("a late answer about the file", ["black": RawBlack.found(m.library.frame(a.id)?.developSource), "details": shown.count, "early_part": shown.first == first])
                r.check(first != nil && first != last, "the file's answer came after its first develop: its render is another")
                r.check(shown.last == last, "and the zoom's detail is of the file as answered (\(shown.count) shown)")
                // An answer that comes once the canvas is at rest and the pans' margin is made: nothing else asks then.
                RawBlack.enabled = false
                RawBlack.forgetAll()
                s.sourceChanged()
                await rest(3)
                let after = asked()
                r.check(after != last && s.fullView.shownStamp == after, "an answer at rest too: the detail is of the render as it stands (\(s.fullView.shownStamp == last ? "still the one before" : "another"))")
                return
            }

            // Opens and switches.
            if has("open") {
                for (k, p) in all.prefix(3).enumerated() {
                    await row("open cold: \(p.fileName)\(k == 0 ? " (first)" : "")") {
                        let t = now()
                        guard let s = await open(p.id) else { return ["shown": false] }
                        let made = now()
                        _ = await until(5) { !self.drewTimes(after: t).isEmpty && s.developed != nil }
                        return ["developed_ms": r1((made - t) * 1000), "first_picture_ms": r1(((drewTimes(after: t).first ?? 0) - t) * 1000)]
                    }
                }
                for _ in 0..<2 {
                    for p in all.prefix(3) {
                        await row("switch warm: \(p.fileName)", settle: 1) {
                            let t = now()
                            _ = await open(p.id)
                            return ["developed_ms": r1((now() - t) * 1000), "first_picture_ms": r1(((drewTimes(after: t).first ?? 0) - t) * 1000)]
                        }
                    }
                }
            }
            guard let s = await open(a.id) else { return r.check(false, "Develop opens \(a.fileName)") }
            s.show(.develop)
            await rest()

            if parts?.contains("glass") == true {
                // Enable HDR drawn from a surface: the panel gives the window EDR for it as for the copied picture, and a held
                // print slider in HDR.
                s.switchHDR(true)
                _ = await until(15) { !s.isCatchingUp && HDRImageProbe.drawn.values.contains { $0.hdr } }
                try? await Task.sleep(for: .seconds(4))
                HDRScreen.shared.read()
                r.note("HDR on the glass", ["surface": !PictureSurface.off, "hdr_drawn": HDRImageProbe.drawn.values.contains { $0.hdr },
                                             "potential": r1(HDRScreen.shared.potential), "granted": (HDRScreen.shared.current * 100).rounded() / 100])
                await row("held drag in HDR, print brightness") { await self.drag(s, print: true, up: true) }
                try? await Task.sleep(for: .seconds(1))
                await row("held drag in HDR, exposure") { await self.drag(s, print: false, up: true) }
            }
            if has("drag"), parts?.contains("glass") != true {
                for (name, print) in [("exposure", false), ("print brightness", true)] {
                    for turn in 0..<2 {
                        await row("held drag, \(name) \(turn + 1)") { await self.drag(s, print: print, up: turn == 0) }
                    }
                    // A hand: the button goes down on the knob a moment before it moves.
                    await row("held drag, \(name), pressed 80 ms before it moves") { await self.drag(s, print: print, up: true, pressed: 80) }
                }
            }
            if has("drag"), parts?.contains("glass") != true {
                s.changeEdit { $0.exposure = 0.3 }
                await rest()
                await row("held drag, exposure, Edit's layer on it") { await self.drag(s, print: false, up: true) }
                await row("held drag, print brightness, Edit's layer on it") { await self.drag(s, print: true, up: true) }
                s.changeEdit { $0 = Adjustments() }
                await rest()
            }
            if has("placement") { await placement(s) }
            if has("edit") {
                s.show(.edit)
                await rest()
                for turn in 0..<2 {
                    await row("held drag, Edit exposure \(turn + 1)") {
                        var set: [(Double, Double)] = []
                        s.beganEdit()
                        let t0 = now()
                        for k in 1...200 {
                            let v = (turn == 0 ? 1.0 : -1.0) * Double(k) / 200
                            set.append((now(), v))
                            s.moveEdit { $0.exposure = v }
                            try? await Task.sleep(for: .milliseconds(8))
                        }
                        let lift = now()
                        s.endedEdit()
                        _ = await until(3) { s.layer2.shownAdjustments == s.edit.adjustments }
                        let end = now()
                        let landed = TransitionMarks.marks.filter { $0.name == "layer2.landed" }.map(\.at)
                        let g = zip(landed.dropFirst(), landed).map { ($0 - $1) * 1000 }.sorted()
                        return ["updates": landed.count, "first_ms": r1(((landed.first ?? 0) - t0) * 1000), "gap_ms": [r1(pick(g, 0.5)), r1(pick(g, 0.95)), r1(g.last ?? -1)],
                                "settled_ms": r1((end - lift) * 1000)]
                    }
                }
                s.changeEdit { $0 = Adjustments() }
                s.show(.develop)
                await rest()
            }
            if has("film") {
                let films = ["kodak_ektar_100", "kodak_gold_200", "kodak_portra_160", "kodak_portra_400"].filter { StockCatalog.shared.stock($0) != nil }
                for f in films {
                    await row("film: \(f)", settle: 1) {
                        let t = now()
                        s.change { $0.params.filmStock = f }
                        _ = await until(20) { !s.isCatchingUp }
                        return ["developed_ms": r1((now() - t) * 1000)]
                    }
                }
            }
            if has("zoom") { await zoom(s) } else if has("parts") {      // the equality rows alone
                await agrees(s) { on in NotificationCenter.default.post(name: MacDriver.zoomHundred, object: on) }
            }
            if has("repair") { await repair(s) }
            if has("export") { await export(all) }
        }

        /// A slider held for 1.6 s, a pointer event every 8 ms, then lifted: through the slider's own `SliderWrites`, which
        /// paces the writes by what each one costs. (Driven past it, a write an event, a drag of the old code ran to 7-12 s
        /// of main thread that no person's hand ever met.)
        func drag(_ s: OpenFrameSession, print: Bool, up: Bool, pressed: Int = 0) async -> [String: Any] {
            var set: [(at: Double, v: Double)] = []
            func value(_ e: FrameEdit) -> Double { print ? e.params.printBrightnessStops : e.params.exposureCompensationEV }
            var landed: [(at: Double, v: Double)] = []
            var last: String? = s.shownStamp
            var covered = 0                       // pictures that came while the zoom's detail lay over them
            let watch = Task { @MainActor in
                while !Task.isCancelled {
                    if let d = s.shownStamp, d != last { last = d; if s.isDragging, s.fullView.detail != nil { covered += 1 }; landed.append((CACurrentMediaTime(), s.pictureEdit.map(value) ?? .nan)) }
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            let writes = SliderWrites(), length = 1.6
            var events = 0, written = 0
            var t0 = now()
            s.began(print ? .print : .shoot)
            if pressed > 0 { try? await Task.sleep(for: .milliseconds(pressed)); t0 = now() }
            while now() - t0 < length {
                let v = (up ? 1.5 : -1.5) * ((now() - t0) / length * 200).rounded() / 200
                if v != set.last?.v {
                    events += 1
                    set.append((now(), v))
                    writes.write { written += 1; s.move { if print { $0.params.printBrightnessStops = v } else { $0.params.exposureCompensationEV = v } } }
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
            writes.flush()
            let lift = now()
            s.ended()
            _ = await until(10) { !s.isCatchingUp && landed.last.map { abs($0.v - set.last!.v) < 1e-9 } == true }
            watch.cancel()
            let settled = now()
            let during = landed.filter { $0.at <= lift }
            // How old the shown value was when its picture came: from its being set to its develop on the page.
            let ages = landed.compactMap { l in set.last { abs($0.v - l.v) < 1e-9 }.map { (l.at - $0.at) * 1000 } }.sorted()
            // The longest the page went without a new picture, from the first move to the last one.
            let points = [t0] + landed.map(\.at)
            let gaps = zip(points.dropFirst(), points).map { ($0 - $1) * 1000 }.sorted()
            r.note(print ? "print drag" : "film drag", ["during": during.count])
            r.check(during.count >= 5, "a held \(print ? "print" : "film")-side drag of \(r1(lift - t0)) s shows its develops as it moves: \(during.count) while held")
            // The pictures go to the canvas's layer, not through the page (`OpenFrameSession.present`).
            let bodies = TransitionMarks.marks.filter { $0.name == "canvas.body" && $0.at >= t0 && $0.at <= lift }.count
            r.check(bodies * 4 <= during.count, "a held drag's pictures do not make the page again: its canvas \(bodies) times for \(during.count) pictures")
            r.check(covered == 0, "no develop of a held drag comes under the zoom's detail of the picture before (\(covered))")
            // The first picture's way: the first write, its job asked, the job's end and the glass.
            func first(_ n: String) -> Double { TransitionMarks.marks.first { $0.name == n && $0.at >= t0 }.map { r1(($0.at - t0) * 1000) } ?? -1 }
            let way = ["move": first("drag.move"), "ask": first("drag.ask"), "ended": first("job.ended"), "on": first("drag.on")]
            return ["first_way_ms": way, "held_s": r1(lift - t0), "events": events, "writes": written, "pictures_while_held": during.count, "first_ms": r1(((landed.first?.at ?? 0) - t0) * 1000), "age_ms": [r1(pick(ages, 0.5)), r1(ages.last ?? -1)],
                    "gap_ms": [r1(pick(gaps, 0.5)), r1(pick(gaps, 0.95)), r1(gaps.last ?? -1)], "settled_ms": r1((settled - lift) * 1000)]
        }

        /// A pasted Scene Placement solved while a slider is held (the engine answers when the held develop lands) is the edit's
        /// after the lift, with the slider's value beside it.
        func placement(_ s: OpenFrameSession) async {
            let began = s.edit
            s.began(.shoot)
            s.change { e in e.params.sceneLatitude.highlightPullBack = 1; e.params.sceneLatitude.active = false; e.placementNeedsFit = true }
            s.move { $0.params.exposureCompensationEV = 0.25 }
            let asked = s.edit.params.sceneLatitude
            // The hand rests without letting go: the develop lands, and the engine solves the placement of it.
            let solved = await until(20, every: 30) { !s.edit.placementNeedsFit }
            let answer = s.edit.params.sceneLatitude, shown = s.shownEdit.params.sceneLatitude
            s.move { $0.params.exposureCompensationEV = 0.4 }
            s.ended()
            let kept = s.edit.params.sceneLatitude
            r.note("a placement solved under a held slider", ["solved": solved, "active": answer.active, "pull_back": answer.highlightPullBack])
            // Solved, or refused by this photograph: either way an answer written into the edit.
            r.check(solved && answer != asked, "the engine answered the pasted placement while the slider was held")
            r.check(shown == answer && kept == answer && !s.edit.placementNeedsFit, "and is the edit's after the lift, not the one before it")
            r.check(s.edit.params.exposureCompensationEV == 0.4, "with the slider's value beside it")
            s.change { $0 = began }
            _ = await until(20) { !s.isCatchingUp }
        }

        func zoom(_ s: OpenFrameSession) async {
            func hundred(_ on: Bool) { NotificationCenter.default.post(name: MacDriver.zoomHundred, object: on) }
            func ready(_ t: Double, _ was: CGRect? = nil) async -> [String: Any] {
                var states: [String] = []
                let ok = await until(60) {
                    let w = "\(s.fullView.state)".prefix(9).description
                    if states.last != w { states.append(w) }
                    return s.fullView.detail != nil && s.fullView.detail?.rect != was && s.fullView.state == .ready
                }
                return ["shown": ok, "detail_ms": r1((now() - t) * 1000), "states": states]
            }
            // What a zoom, a pan or an edit there renders: the part on screen, never the frame (`FullView.look`).
            let was = seen, whole = s.frame?.originalSize ?? PixelSize(width: 1, height: 1)
            await row("zoom to 100 %, no render kept") {
                let t = now()
                hundred(true)
                return await ready(t)
            }
            for k in 0..<4 {
                await row("pan at 100 %, \(k + 1)", settle: 0.2) {
                    let was = s.fullView.detail?.rect, t = now()
                    NotificationCenter.default.post(name: DevelopCanvas.checkPan, object: CGSize(width: k % 2 == 0 ? 120 : -120, height: 60))
                    return await ready(t, was)
                }
            }
            await row("an exposure tap at 100 %") {
                let t = now()
                s.change { $0.params.exposureCompensationEV += 0.5 }
                _ = await until(10) { !s.isCatchingUp }
                let developed = now()
                var f = await ready(t)
                f["developed_ms"] = r1((developed - t) * 1000)
                return f
            }
            await row("a print tap at 100 %") {
                let t = now()
                s.change { $0.params.printBrightnessStops += 0.2 }
                _ = await until(10) { !s.isCatchingUp }
                let developed = now()
                var f = await ready(t)
                f["developed_ms"] = r1((developed - t) * 1000)
                return f
            }
            await row("an exposure drag at 100 %") {
                var f = await drag(s, print: false, up: false)
                let t = now()
                f.merge(await ready(t)) { a, _ in a }
                return f
            }
            for share in [0.5, 0.33] {
                await row("zoom to \(Int(share * 100)) %") {
                    let was = s.fullView.detail?.rect, t = now()
                    NotificationCenter.default.post(name: MacDriver.zoomHundred, object: share as NSNumber)
                    return await ready(t, was)
                }
                await row("a pan at \(Int(share * 100)) %", settle: 0.2) {
                    let was = s.fullView.detail?.rect, t = now()
                    NotificationCenter.default.post(name: DevelopCanvas.checkPan, object: CGSize(width: 0, height: 60))
                    return await ready(t, was)
                }
            }
            await row("back to fit") { hundred(false); _ = await until(2) { s.fullView.detail == nil }; return [:] }
            // (At a third of its pixels a part may be the frame: it is still the part the canvas shows, never a file of it.)
            let full = jobs(since: was).filter { $0.kind == JobKind.fullView.rawValue }
            let large = full.filter { $0.megapixels * 1.02 > whole.megapixels }.count
            r.check(!full.isEmpty && large == 0, "a zoom, four pans, two taps and a drag at 100 % render what is on screen: \(full.count) parts, \(large) of them the whole frame")
            await agrees(s, hundred)
            await row("zoom to 100 %, the render kept") { let t = now(); hundred(true); return await ready(t) }
            hundred(false)
            await rest()
        }

        /// **The part is the whole render's** (trap 33): the detail on the page made of the part, against the detail of the
        /// same place made of the whole render on disk. With the grain on, one seed for both (`EngineRouter.fixedGrain`: a
        /// whole render draws its own each time): a context cut short shows there first. The glare off, whose field a whole render draws afresh.
        func agrees(_ s: OpenFrameSession, _ hundred: (Bool) -> Void) async {
            let began = s.edit
            EngineRouter.fixedGrain = 4242
            defer { EngineRouter.fixedGrain = nil }
            s.change { $0.params.grainActive = true; $0.params.glareActive = false }
            await agrees("the film alone", s, hundred)
            // The wide picture printed again; and one whose print reaches further than its negative was kept for (against a part
            // decoded afresh: a whole render draws its glare anew).
            s.change { $0.params.exposureCompensationEV += 0.1 }
            await agrees("a print edit after the wide part", s, hundred) { $0.params.printBrightnessStops += 0.2 }
            s.change { $0.params.glareActive = true }
            await agrees("more glare after the wide part", s, hundred, afresh: true) { $0.params.effects.glare = 6 }
            s.change { $0.params.glareActive = false }
            // 修复 on the part: a heal, a clone of what the heal left, and a clone whose donor is off the part.
            s.change { e in
                var layer = RepairLayer(name: "perf", madeOn: MaskMadeOn(lensCorrection: e.decode.lensCorrection, lensWord: ""))
                var clone = RepairSpot(centre: MaskPoint(0.52, 0.52), radius: 0.012, shift: RepairShift(-0.02, -0.02)), far = clone
                clone.mode = .clone; clone.made = 2
                far = RepairSpot(centre: MaskPoint(0.47, 0.51), radius: 0.012, shift: RepairShift(-0.05, -0.33)); far.mode = .clone; far.made = 3
                var heal = RepairSpot(centre: MaskPoint(0.5, 0.507), radius: 0.015, shift: RepairShift(0.03, 0.01)); heal.made = 1
                layer.spots = [heal, clone, far]
                e.repairs = [layer]
            }
            await agrees("three repairs", s, hundred)
            s.makeLayer(.gradient, parts: [.linear(MaskLinear(a: MaskPoint(0.45, 0.45), b: MaskPoint(0.55, 0.55)))], stage: .scene)
            if let x = s.layerPick.maskID { s.changeLayer(x) { $0.scene?.exposure = 1.5 } }
            await agrees("the repairs and a scene layer", s, hundred)
            s.change { $0 = began }
            _ = await until(20) { !s.isCatchingUp }
        }

        func agrees(_ name: String, _ s: OpenFrameSession, _ hundred: (Bool) -> Void, afresh: Bool = false,
                    _ after: ((inout FrameEdit) -> Void)? = nil) async {
            _ = await until(20) { !s.isCatchingUp }
            func detail(_ after: ((inout FrameEdit) -> Void)? = nil) async -> FullView.Detail? {
                hundred(true)
                _ = await until(60) { s.fullView.detail != nil && s.fullView.state == .ready }
                if let after {
                    let one = seen
                    _ = await until(8) { jobs(since: one).contains { $0.kind == JobKind.fullView.rawValue } }
                    try? await Task.sleep(for: .milliseconds(500))
                    s.change(after)
                    _ = await until(20) { !s.isCatchingUp }
                    _ = await until(60) { s.fullView.detail != nil && s.fullView.state == .ready }
                }
                try? await Task.sleep(for: .milliseconds(400))
                let d = s.fullView.detail
                hundred(false)
                _ = await until(5) { s.fullView.detail == nil }
                await rest(0.5)
                return d
            }
            let was = FullView.wholeOnly
            FullView.wholeOnly = false
            let before = seen
            let part = await detail(after)
            let made = jobs(since: before).filter { $0.kind == JobKind.fullView.rawValue }.map(\.megapixels).max() ?? 0
            if afresh { try? await Task.sleep(for: .seconds(12)) } else { FullView.wholeOnly = true }
            let whole = await detail()
            FullView.wholeOnly = was
            guard let part, let whole, part.rect == whole.rect, part.image.width == whole.image.width, part.image.height == whole.image.height,
                  let a = part.image.dataProvider?.data as Data?, let b = whole.image.dataProvider?.data as Data?, a.count == b.count else {
                r.check(false, "the zoom's part and the whole render's are of one place and size"); return
            }
            var worst = 0, past = 0, any = 0
            a.withUnsafeBytes { p in b.withUnsafeBytes { q in
                let x = p.bindMemory(to: UInt16.self), y = q.bindMemory(to: UInt16.self)
                for i in 0..<x.count { let d = abs(Int(x[i]) - Int(y[i])); if d > worst { worst = d }; if d > 8 { past += 1; }; if d > 0 { any += 1 } }
            } }
            r.note("part against whole, \(name)", ["part_mp": r1(made), "worst": worst, "past_8": past, "any": any, "size": "\(part.image.width)x\(part.image.height)"])
            r.check(worst <= 2, "\(name): the zoom's part is the whole render's there: worst \(worst) of 65535, \(any) samples of \(a.count / 2) differ")
            r.check(made > 0 && made * 2 < (s.frame?.originalSize.megapixels ?? 0), "\(name): it is a part that was rendered (\(r1(made)) MP)")
        }

        func repair(_ s: OpenFrameSession) async {
            var id: UUID?
            await row("Repair entered") {
                let t = now()
                id = await MacRepairCheck.pressRepairButton(s)
                return ["entered": id != nil, "ms": r1((now() - t) * 1000)]
            }
            guard id != nil else { return }
            await row("20 repair marks") {
                let t = now()
                for k in 0..<20 {
                    s.addRepair(spot: MaskPoint(0.2 + 0.03 * Double(k), 0.3 + 0.01 * Double(k)))
                    try? await Task.sleep(for: .milliseconds(30))
                }
                _ = await until(20) { (s.pickedRepairLayer?.spots.count ?? 0) >= 20 }
                return ["marks": s.pickedRepairLayer?.spots.count ?? 0, "ms": r1((now() - t) * 1000)]
            }
            await row("Repair left") { let t = now(); s.pick(row: .film); _ = await until(20) { !s.isCatchingUp }; return ["developed_ms": r1((now() - t) * 1000)] }
        }

        func export(_ photos: [LibraryFrame]) async {
            await row("export: \(photos.count) at Full, JPEG", settle: 6) {
                let folder = out.appending(path: "exports")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let run = MacExportRun.shared
                run.reset()
                let t = now()
                let recipe = ExportRecipe(format: .jpeg, size: .full, colour: .displayP3, destination: .files)
                _ = run.start(photos.map(\.id), recipe: recipe, folder: folder, exporter: m.exporter)
                _ = await until(600, every: 20) { !run.isRunning }
                let s = now() - t
                let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                try? FileManager.default.removeItem(at: folder)
                return ["files": files.count, "s": r1(s), "s_each": r1(s / Double(max(files.count, 1)))]
            }
        }
    }
}
#endif
