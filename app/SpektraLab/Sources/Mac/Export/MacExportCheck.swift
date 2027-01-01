//  MacExportCheck.swift — a debug build's proof of the Mac's Export page, in the running app.
//
//      CFFIXED_USER_HOME=<scratch>/home SpektraLab --export-check <dir> \
//          [--export-check-pictures <folder> …] [--export-check-exit]
//
//  In the gate since 2026-12-23 (the owner): `tools/export_check.sh`, which reads the exit code (0 passed, 1 not, 2 no pictures).
//
//  Drives the page the owner asked for (`MacExportPage`, `MacExportRun`) with real RAWs and writes
//  `<dir>/report.json`, every step timed, with what each file read back as (ImageIO, not the app's writer):
//
//  A. **A batch from the library**: five pictures copied into a scratch folder, linked as a Finder folder
//     source; one deleted before the page opens (never a frame: left out, and said), one deleted after its
//     frame was made (its original cannot be read: said on its line); the library's own Export page
//     presented over it (`MacLibraryBrowser.exportAsked`) and **its own Export pressed**, into a folder that
//     already holds a file of the first picture's name. The three that can go must each be in the folder
//     at the recipe's format, pixel size and colour space, the clash named "-2" and the old file untouched;
//     and one after another: never two of the batch's jobs under way at once (the scheduler's own view,
//     sampled), each ending before the next begins.
//  B. **Stop half way**: a 16-bit TIFF batch of three, stopped while the second is under way. The first
//     must be in its folder whole; nothing else, and no part of a file, may be.
//  C. **Develop's one picture**: the file the old path made (the service's batch, as the window's Exporting
//     sheet handed it to the system's Files browser) against the file Develop's Export now makes (the
//     router's `.export`, which on the Mac is this page), pressed with the same recipe: same container,
//     pixels and space, and the pixels compared.
//
//  D. **The estimate and the name** (2026-11-11): every format at full size and a small JPEG, each file
//     against the page's estimate of it (`ExportEstimate`), and 1.x's naming on the first (issue #111). D9 (PR
//     #159): a 960 px JPEG, which the estimate samples at its own size and colour space.
//  E. **A Share's file is its batch's** (PR #159): a second service's launch sweep leaves it, `clear` removes it.
//  F. **Stop and a new batch while the LUT list is read** (a launch's first seconds): the stopped batch's worker
//     ends in its wait and submits nothing.
//
//  G. **An agent's crop, white balance and preview** (PR #184; E has the preview beside a Share): `AgentExecutor` itself,
//     on a JPEG made here: what is for a RAW is refused, a labelled ratio is the file's, under a film edge too.
//
//  `--export-restart-check` (PR #159, no pictures, about 3 s): a stopped batch's job that returns late, over a
//  scheduler whose engine holds it, never touches the batch that replaced it.
//
//  The page is drawn to `<dir>/page-*.png` at each step (its own view, as the window holds it: a presented
//  page is not in `--capture-window`'s picture). Pictures are only read from where they are; every file
//  written is under `<dir>`. Not in a release build.

#if DEBUG
import Foundation
import CryptoKit
import ImageIO
import UIKit
import UniformTypeIdentifiers

@MainActor
enum MacExportCheck {
    // MARK: the page's hooks

    /// How many pictures each Export page that appeared had, in order.
    private(set) static var pagesShown: [Int] = []
    /// The page in front's own Export button: a recipe and a folder pressed into it.
    private static var press: ((ExportRecipe, URL?) -> Void)?

    static func pageShown(_ count: Int) { pagesShown.append(count) }
    static func attach(_ press: @escaping (ExportRecipe, URL?) -> Void) { self.press = press }
    /// The driver's `export.go` (`MacDriver`): the page in front's Export pressed, with the last recipe,
    /// into `<home>/Exported` (made if it is not there). False with no page to press.
    static func pressFront(recipe: ExportRecipe) -> Bool {
        guard let press else { return false }
        let folder = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Exported")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var r = recipe
        r.destination = .files
        press(r, folder)
        return true
    }

    // MARK: running

    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        if arguments.contains("--export-restart-check") {
            Task {
                let passed = await checkStoppedBatchRestart()
                print("export-restart-check: \(passed ? "PASS" : "FAIL")")
                await model.macLibrary.host.shutdown()
                exit(passed ? 0 : 1)
            }
            return
        }
        // The folder is a path: anything else after `--export-check` is not this check's.
        guard let i = MacCheckFolder.index(of: "--export-check", in: arguments) else { return }
        let out = URL(fileURLWithPath: arguments[i + 1])
        var pictures: [URL] = []
        if let p = arguments.firstIndex(of: "--export-check-pictures") {
            pictures = arguments[(p + 1)...].prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
        }
        if pictures.isEmpty {
            guard let root = ProcessInfo.processInfo.environment["SPK_TEST_IMAGES"], !root.isEmpty else {
                print("export-check: supply --export-check-pictures or SPK_TEST_IMAGES; no fixtures were run")
                if arguments.contains("--export-check-exit") { exit(2) }
                return
            }
            pictures = [URL(fileURLWithPath: root + "/Nikon Z7ii"), URL(fileURLWithPath: root + "/A7m3")]
        }
        let exits = arguments.contains("--export-check-exit")
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let report: [String: Any]
            if arguments.contains("--export-check-delivery"), let input = pictures.first {
                do { report = try await delivery(model, out: out, input: input) }
                catch { report = ["failures": [error.localizedDescription]] }
            } else {
                report = await run(model, out: out, pictures: pictures)
            }
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            let failures = report["failures"] as? [String] ?? ["no report"]
            print("export-check: \(report["passed"] as? Bool == true ? "PASS" : "FAIL (\(failures.count))")")
            print("export-check: wrote \(out.appending(path: "report.json").path)")
            if exits {
                await model.macLibrary.host.shutdown()
                exit(report["passed"] as? Bool == true ? 0 : 1)
            }
        }
    }

    /// A scheduler job that stays in flight after Stop until the check lets
    /// it return. A real engine can also finish while cancellation is in flight.
    private actor RestartEngine: DevelopEngine {
        nonisolated let name = "export restart check"
        nonisolated let makesPictures = false
        nonisolated let effectVersions = "check"
        private var held: [UUID: CheckedContinuation<Void, Never>] = [:]

        func run(_ job: RenderJob, mode: RenderMode,
                 progress: @escaping @Sendable (RenderProgress) -> Void) async throws -> RenderResult {
            await withCheckedContinuation { held[job.id] = $0 }
            return RenderResult(seconds: 0, peakBytes: 0, reprint: false, size: job.canvas)
        }

        func release(_ id: UUID) { held.removeValue(forKey: id)?.resume() }
        func isHeld(_ id: UUID) -> Bool { held[id] != nil }
        nonisolated func cancel(_ id: UUID) {}
        func trim() async -> UInt64 { 0 }
        func heldBytes() async -> UInt64 { 0 }
    }

    private static func checkStoppedBatchRestart() async -> Bool {
        let engine = RestartEngine()
        let queue = RenderQueue(engine: engine, defaults: nil)
        let library = FrameCatalog(DemoLibrary.seed(.home))
        guard library.frames.count >= 2 else { return false }
        let exporter = ExportService(library: library, scheduler: queue)
        let first = library.frames[0].id, next = library.frames[1].id
        let recipe = ExportRecipe(format: .jpeg, size: .longEdge(320), colour: .sRGB, destination: .files)
        exporter.start([first], recipe: recipe)
        guard await until(5) { queue.snapshots.contains { $0.job.frameID == first } },
              let firstJob = queue.snapshots.first(where: { $0.job.frameID == first })?.id else { return false }
        let deadline = Date().addingTimeInterval(5)
        while await !engine.isHeld(firstJob), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard await engine.isHeld(firstJob) else { return false }

        exporter.stop()
        exporter.start([next], recipe: recipe)
        guard await until(5) { queue.snapshots.contains { $0.job.frameID == next } },
              let nextJob = queue.snapshots.first(where: { $0.job.frameID == next })?.id else {
            await engine.release(firstJob)
            return false
        }
        var earlyFinish = false
        await engine.release(firstJob)
        for _ in 0..<150 {
            earlyFinish = earlyFinish || !exporter.isExporting
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard await engine.isHeld(nextJob) else { return false }
        await engine.release(nextJob)
        let finished = await until(5) { !exporter.isExporting }
        print("export-restart-check: replacement ended before its job returned: \(earlyFinish)")
        return !earlyFinish && finished && exporter.batch?.items.first?.id == next
            && exporter.batch?.items.first?.state == .done
    }

    static var preparePair: ((ExportRecipe, ExportRecipe, URL) -> Void)?
    static var showDetails: (() -> Void)?
    private(set) static var blockedOutput: (slot: Int, url: URL)?

    // --export-check-delivery uses ten local JPEGs and never opens their originals in the library.
    private static func delivery(_ model: AppServices, out: URL, input: URL) async throws -> [String: Any] {
        let fm = FileManager.default, r = Report(), run = MacExportRun.shared
        let root = out.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let card = root.appending(path: "Card"), target = root.appending(path: "Output")
        try fm.createDirectory(at: card, withIntermediateDirectories: true)
        let sources = try fm.contentsOfDirectory(at: input, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.path < $1.path }.prefix(10)
        for (i, file) in sources.enumerated() { try fm.copyItem(at: file, to: card.appending(path: "Test-\(i).jpg")) }
        let store = model.macLibrary
        await store.start()
        _ = try await store.open(card)
        await store.loadAll()
        let rows = store.images.filter { $0.fileName.hasPrefix("Test-") }
        MacLibraryBrowser.shared.selection = Set(rows.map(\.id))
        MacLibraryBrowser.shared.exportAsked = true
        let ready = await until(60) { pagesShown.last == 10 && press != nil }
        let frames = rows.compactMap { row in model.library.frames.first { $0.picture.fileURL?.lastPathComponent == row.fileName } }
        guard ready, frames.count == 10 else { return ["failures": ["Expected ten frames on Export, found \(frames.count)"]] }
        var web = ExportRecipe(format: .jpeg, size: .longEdge(640), colour: .sRGB)
        web.jpegByteLimit = 2_000_000
        let printFile = ExportRecipe(format: .tiff, size: .longEdge(960), colour: .proPhoto)
        // Point one TIFF at an ordinary file instead of a directory, then retry just that receipt.
        let blocker = root.appending(path: "not-a-directory")
        try Data().write(to: blocker)
        blockedOutput = (13, blocker)
        defer { blockedOutput = nil }
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        preparePair?(web, printFile, target)
        try? await Task.sleep(for: .milliseconds(600))
        snapshot("pair", out: out)
        press?(web, target)
        let started = run.isRunning && run.pictureIDs == Set(rows.map(\.id))
        let ended = await until(300) { run.isFinished }
        blockedOutput = nil
        try? await Task.sleep(for: .milliseconds(350))
        snapshot("problem", out: out)
        r.check(started && ended && run.lines.count == 20, "ten pictures make twenty delivery lines")
        r.step("Delivery", 0, ["lines": run.lines.count, "saved": run.saved, "folder": target.path,
                               "problems": run.problems.map { $0.name + ": " + ($0.problem ?? "") }])
        r.check(run.saved == 19 && run.retryable == [13], "one TIFF failed to land")
        guard run.retryable == [13] else { return ["passed": r.failures.isEmpty, "steps": r.steps, "failures": r.failures] }
        func hashes() throws -> [Int: SHA256.Digest] {
            var result: [Int: SHA256.Digest] = [:]
            for line in run.lines {
                if case .saved(let url) = line.state { result[line.id] = SHA256.hash(data: try Data(contentsOf: url)) }
            }
            return result
        }
        let before = try hashes(), receipts = run.lines
        r.check(run.receipts.map(\.id) == (0..<10).flatMap { [$0, $0 + 10] }, "each photo has its two receipts together")
        r.check(Set(receipts.prefix(10).compactMap(\.frameID)) == Set(frames.map(\.id)), "all ten originals are represented")
        // The second recipe must not silently deliver a newer edit alongside its earlier JPEG.
        guard let changed = receipts[13].frameID, let original = model.library.frame(changed) else {
            return ["failures": ["missing retry original"]]
        }
        model.library.update(changed) { $0.edit.adjustments.brightness += 10 }
        let attempted = run.retryDelivery(exporter: model.exporter)
        let refused = await until(60) { run.isFinished }
        r.check(attempted && refused && run.saved == 19 && run.retryable == [13], "a different edit cannot replace the missing TIFF")
        model.library.update(changed) { $0.edit = original.edit }
        let retried = run.retryDelivery(exporter: model.exporter)
        let one = model.exporter.batch?.items.count == 1
        let finished = await until(120) { run.isFinished }
        let after = try hashes()
        r.check(retried && one && finished && run.saved == 20 && run.retryable.isEmpty, "only the failed item ran again")
        r.check(before.count == 19 && before.allSatisfy { id, hash in
            after[id] == hash && receipts[id] == run.lines[id]
        }, "nineteen file hashes, paths and receipts stayed unchanged")
        showDetails?()
        try? await Task.sleep(for: .milliseconds(650))
        snapshot("receipts", out: out)
        for line in run.lines {
            guard case .saved(let url) = line.state, let details = line.details else {
                r.check(false, "missing file details for \(line.name)")
                continue
            }
            var facts = readBack(url)
            facts["iccBytes"] = details.iccBytes
            let spec = line.id < 10 ? web : printFile
            r.check(line.frameID == run.lines[line.id % 10].frameID
                    && (line.id < 10 ? details.profile.contains("sRGB") : details.iccBytes > 0 && details.profile.contains("ROMM"))
                    && url.deletingLastPathComponent().lastPathComponent == spec.format.rawValue
                    && (facts["complete"] as? Bool) == true && facts["depth"] as? Int == spec.format.bitDepth
                    && facts["width"] as? Int == details.size.width && facts["height"] as? Int == details.size.height
                    && facts["profile"] as? String == details.profile, "read back \(line.name)")
            r.step(line.name, 0, facts)
        }
        // Removal before the worker's first turn must not leave a batch waiting forever.
        let local = FrameCatalog(DemoLibrary.seed(.home))
        if let id = local.frames.first?.id {
            let service = ExportService(library: local, scheduler: RenderQueue(engine: RestartEngine(), defaults: nil))
            service.start([id], recipe: web)
            local.remove([id])
            let released = await until(2) { !service.isExporting }
            r.check(released, "a removed frame ends its export slot")
            service.stop()
        }
        let scratch = MacExportRun()
        let alternate = root.appending(path: "Alternate")
        let ids = [frames[0].id]
        let began = scratch.startPair(ids, recipe: printFile, also: web, folder: alternate, exporter: model.exporter)
        scratch.stop()
        let stopped = await until(10) { scratch.isFinished }
        r.check(began && stopped && scratch.saved == 0 && scratch.retryable == [0, 1]
                && !fm.fileExists(atPath: alternate.path), "Stop before the first job leaves both recipes unstarted")
        let restarted = scratch.retryDelivery(exporter: model.exporter)
        model.exporter.stop()
        let interrupted = await until(10) { scratch.isFinished }
        r.check(restarted && interrupted && scratch.saved == 0 && scratch.retryable == [0, 1]
                && !fm.fileExists(atPath: alternate.path), "a service cancellation also leaves both recipes unstarted")
        let resumed = scratch.retryDelivery(exporter: model.exporter)
        let delivered = await until(60) { scratch.isFinished }
        r.check(resumed && delivered && scratch.saved == 2 && scratch.lines.compactMap { $0.details?.depth } == [16, 8],
                "resume both recipes in reverse format order")
        let firstFiles = scratch.lines
        var impossible = web
        impossible.jpegByteLimit = 1
        let capped = scratch.startPair(ids, recipe: impossible, also: printFile, folder: alternate, exporter: model.exporter)
        let done = await until(60) { scratch.isFinished }
        r.check(capped && done && scratch.saved == 1 && scratch.retryable == [0]
                && scratch.lines.first?.problem?.contains(L(shown: ExportWriter.Failure.jpegLimit.text)) == true,
                "an impossible JPEG cap reports the cause while TIFF still succeeds")
        if case .saved(let existing)? = firstFiles.first?.state, case .saved(let next)? = scratch.lines.last?.state {
            r.check(existing != next && fm.fileExists(atPath: existing.path) && fm.fileExists(atPath: next.path),
                    "a repeated TIFF name gets its own file without replacing the earlier one")
        } else {
            r.check(false, "missing TIFF receipt after name collision")
        }

        // Identity, source lifetime and receipts of an ordinary full export.
        // The card and every file touched below are private fixture copies.
        let id = frames[0].id
        guard let source = model.library.frame(id)?.developSource,
              source.deletingLastPathComponent().resolvingSymlinksInPath().path == card.resolvingSymlinksInPath().path else {
            return ["failures": ["missing scratch original"]]
        }
        model.library.update(id) {
            $0.edit.params.grainActive = false
            $0.edit.params.glareActive = false
            $0.edit.hdrChoice = false
        }
        let full = ExportRecipe(format: .jpeg, size: .full, colour: .sRGB)
        func send(_ label: String, _ recipe: ExportRecipe, expectCopy: Bool,
                  expectZoom: Bool = false) async throws -> URL {
            let t0 = ContinuousClock.now
            guard scratch.start([id], recipe: recipe, folder: alternate, exporter: model.exporter),
                  case .saved(let file)? = await scratch.consumeAgentReceipt().first?.state else {
                throw CocoaError(.fileWriteUnknown)
            }
            let how = model.scheduler.records.last { $0.kind == JobKind.export.rawValue }?.measurement?.decodedBy ?? ""
            r.step(label, ms(since: t0), ["delivery": how])
            r.check((how == "the completed export cloned on disk") == expectCopy &&
                    (how == "the full render kept on disk") == expectZoom, label)
            return file
        }
        let originalJPEG = try await send("first full export renders", full, expectCopy: false)
        let bytes = try Data(contentsOf: originalJPEG)
        let canClone = ExportRevision(source) != nil && ExportClone(originalJPEG, bytes: Int64(bytes.count)) != nil
        try Data("user revision".utf8).write(to: originalJPEG)
        let secondJPEG = try await send("second full export uses a private copy when available", full, expectCopy: canClone)
        let firstContents = try Data(contentsOf: originalJPEG), nextContents = try Data(contentsOf: secondJPEG)
        r.check(firstContents == Data("user revision".utf8) && (!canClone || nextContents == bytes),
                "the delivered file and the private copy are independent")
        await model.scheduler.engine.trimWhenIdle()
        let afterIdle = try await send("idle GPU trim preserves the disk copy", full, expectCopy: canClone)
        let afterIdleBytes = try Data(contentsOf: afterIdle)
        r.check(afterIdleBytes == bytes, "idle export has all the original bytes")
        await model.scheduler.engine.trim()
        _ = try await send("a pressure trim releases the disk copy too", full, expectCopy: false)
        var other = full
        other.quality = 74
        _ = try await send("changed quality renders", other, expectCopy: false)
        model.library.update(id) { $0.edit.adjustments.brightness += 10 }
        _ = try await send("changed edit renders", full, expectCopy: false)
        model.library.update(id) { $0.edit.params.grainActive = true }
        _ = try await send("grain renders", full, expectCopy: false)
        _ = try await send("grain renders again", full, expectCopy: false)
        model.library.update(id) { $0.edit.params.grainActive = false; $0.edit.params.glareActive = true }
        _ = try await send("glare renders", full, expectCopy: false)
        _ = try await send("glare renders again", full, expectCopy: false)
        model.library.update(id) { $0.edit.params.glareActive = false }
        // Even a small fixture can ask for the exact full-view job used
        // by the zoom. A later replacement must miss both kinds of cache.
        guard let frame = model.library.frame(id), let plan = model.darkroom.fullPlan?(frame),
              let ask = model.darkroom.fullAsk(frame, plan: plan.plan, source: plan.source, isRAW: plan.isRAW)
        else { return ["failures": ["missing full render plan"]] }
        let view = FullRenderJobs.Made(plan: plan.plan, source: plan.source, isRAW: plan.isRAW, ask: ask)
        guard let job = FullRenderJobs.submit(frame, view, kind: .fullView, asker: .page,
                                              scheduler: model.scheduler, darkroom: model.darkroom),
              case .finished = await model.scheduler.outcome(of: job), FullRenderJobs.reader(view) != nil
        else { return ["failures": ["missing full render"]] }
        _ = try await send("unchanged original can export from zoom", full, expectCopy: false,
                           expectZoom: ExportRevision(source) != nil)
        let moved = root.appending(path: "moved.jpg")
        try fm.moveItem(at: source, to: moved)
        guard scratch.start([id], recipe: full, folder: alternate, exporter: model.exporter) else {
            return ["failures": ["missing file check could not start"]]
        }
        let unavailable = await scratch.consumeAgentReceipt()
        r.check(unavailable.count == 1 && unavailable.first?.problem != nil, "a moved original cannot use a cached export")
        try fm.copyItem(at: moved, to: source)
        _ = try await send("same-name replacement renders", full, expectCopy: false)
        return ["passed": r.failures.isEmpty, "steps": r.steps, "failures": r.failures]
    }

    private final class Report {
        var steps: [[String: Any]] = []
        var failures: [String] = []
        func step(_ name: String, _ ms: Double, _ facts: [String: Any] = [:]) {
            var s = facts
            s["step"] = name
            s["ms"] = (ms * 10).rounded() / 10
            steps.append(s)
            print("export-check: \(name) \(Int(ms)) ms \(facts)")
        }
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures.append(what); print("export-check: FAIL \(what)") }
        }
    }

    private static func ms(since t0: ContinuousClock.Instant) -> Double {
        let d = ContinuousClock.now - t0
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Waits for `done`, at most `seconds`; whether it came.
    private static func until(_ seconds: Double, every ms: Int = 50, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(ms))
        }
        return done()
    }

    /// The scheduler's export jobs, sampled while a batch runs: how many were under way at once at the
    /// most, and when each was first and last seen under way, in the order they began.
    @MainActor private final class JobWatch {
        var most = 0
        var seen: [UUID: (first: Date, last: Date, what: String)] = [:]
        var order: [UUID] = []
        func sample(_ scheduler: RenderQueue) {
            let now = Date()
            let running = scheduler.snapshots.filter { s in
                guard s.job.kind == .export else { return false }
                if case .running = s.state { return true }
                return false
            }
            most = max(most, running.count)
            for s in running {
                if let had = seen[s.id] { seen[s.id] = (had.first, now, had.what) } else {
                    seen[s.id] = (now, now, s.job.what)
                    order.append(s.id)
                }
            }
        }
        /// When the first job was seen under way: the batch's time zero.
        var firstSeen: Date { order.first.flatMap { seen[$0]?.first } ?? Date() }
        /// Each job seen under way began after the one before it was last seen under way.
        var inTurn: Bool {
            zip(order, order.dropFirst()).allSatisfy { a, b in (seen[b]?.first ?? .distantPast) >= (seen[a]?.last ?? .distantFuture) }
        }
        var facts: [[String: Any]] {
            let t0 = order.first.flatMap { seen[$0]?.first } ?? Date()
            return order.compactMap { id in
                seen[id].map { ["file": $0.what, "from_s": round3($0.first.timeIntervalSince(t0)), "to_s": round3($0.last.timeIntervalSince(t0))] }
            }
        }
    }

    /// Runs `batch` to its end while the scheduler is sampled every 10 ms.
    private static func watched(_ model: AppServices, seconds: Double = 600, stopWhen: (() -> Bool)? = nil) async -> JobWatch {
        let watch = JobWatch()
        let run = MacExportRun.shared
        let end = Date().addingTimeInterval(seconds)
        var stopped = false
        while Date() < end, run.isRunning {
            watch.sample(model.scheduler)
            if !stopped, let stopWhen, stopWhen() {
                stopped = true
                run.stop()          // the page's Stop: `MacExportScreen.footer`
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return watch
    }

    static func run(_ model: AppServices, out: URL, pictures: [URL]) async -> [String: Any] {
        let r = Report()
        let fm = FileManager.default
        let store = model.macLibrary
        let browser = MacLibraryBrowser.shared
        let run = MacExportRun.shared
        let work = out.appending(path: "work")
        try? fm.removeItem(at: work)
        for name in ["exports-A", "exports-B", "exports-C", "old-path"] { try? fm.removeItem(at: out.appending(path: name)) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        r.step("start", 0, ["home": NSHomeDirectory(), "engine_writes_files": model.exporter.wroteFiles])
        r.check(model.exporter.wroteFiles, "the engine writes files (a real engine, not the simulation)")

        // The pictures: three Z 7II NEFs and both α7 III ARWs where the folders have them, else the first five RAWs by name
        // (`tools/export_check.sh` hands five of curated_RAW_test's); copied (never moved) into a scratch folder.
        let raws = pictures.flatMap { dir in
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { ["nef", "arw", "dng", "orf", "raf", "rw2", "cr2", "cr3"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let nefs = raws.filter { $0.pathExtension.lowercased() == "nef" }, arws = raws.filter { $0.pathExtension.lowercased() == "arw" }
        let mixed = nefs.count >= 3 && arws.count >= 2
        guard mixed || raws.count >= 5 else {
            r.check(false, "five RAWs to export (found \(raws.count))")
            return ["passed": r.failures.isEmpty, "steps": r.steps, "failures": r.failures]
        }
        // In the batch's order: the third's file goes after its frame is made, the fifth's before the page opens.
        let chosen = mixed ? [nefs[0], arws[0], nefs[1], arws[1], nefs[2]] : Array(raws.prefix(5))
        let card = work.appending(path: "Card")
        try? fm.createDirectory(at: card, withIntermediateDirectories: true)
        for u in chosen { try? fm.copyItem(at: u, to: card.appending(path: u.lastPathComponent)) }
        let unreadable = chosen[2].lastPathComponent, away = chosen[4].lastPathComponent

        await store.start()
        var t0 = ContinuousClock.now
        do { _ = try await store.open(card) } catch { r.check(false, "the scratch folder links: \(error.localizedDescription)") }
        await store.loadAll()
        let rows = chosen.compactMap { u in store.images.first { $0.fileName == u.lastPathComponent } }
        r.step("A: link a folder of five RAWs", ms(since: t0), ["listed": store.images.count, "rows": rows.map(\.fileName)])
        r.check(rows.count == 5, "the folder lists its five pictures (\(rows.count))")
        guard rows.count == 5 else { return ["passed": r.failures.isEmpty, "steps": r.steps, "failures": r.failures] }

        // One goes before the page opens: it never becomes a frame.
        try? fm.removeItem(at: card.appending(path: away))

        // ---- A. The library's Export page, its own button. ----
        t0 = ContinuousClock.now
        browser.selection = Set(rows.map(\.id))
        let shownBefore = pagesShown.count
        browser.exportAsked = true
        let appeared = await until(60) { pagesShown.count > shownBefore && press != nil }
        try? await Task.sleep(for: .milliseconds(600))
        snapshot("page-library", out: out)
        r.step("A: the library's Export page", ms(since: t0), ["appeared": appeared, "pictures": pagesShown.last ?? -1])
        r.check(appeared && pagesShown.last == 5, "the library's Export page opens with the five chosen pictures")

        let frameOf = Dictionary(uniqueKeysWithValues: rows.compactMap { row in
            model.library.frames.first { $0.picture.fileURL?.lastPathComponent == row.fileName }.map { (row.fileName, $0) }
        })
        r.check(frameOf[away] == nil, "the picture whose file went before the page is not made a frame")
        r.check(frameOf.count == 4, "the other four are frames (\(frameOf.count))")

        // One goes after its frame is made: its original cannot be read when its turn comes.
        try? fm.removeItem(at: card.appending(path: unreadable))

        var recipeA = ExportRecipe(format: .jpeg, size: .longEdge(2048), colour: .displayP3, destination: .files)
        recipeA.quality = 90
        let folderA = out.appending(path: "exports-A")
        try? fm.createDirectory(at: folderA, withIntermediateDirectories: true)
        // A file of the first picture's name is in the folder already: it must be neither written over nor lost.
        let clash = folderA.appending(path: recipeA.fileName(stem: (chosen[0].lastPathComponent as NSString).deletingPathExtension))
        let clashBytes = Data("the user's own file, not SpektraLab's".utf8)
        try? clashBytes.write(to: clash)
        let expectA = Dictionary(uniqueKeysWithValues: frameOf.map { ($0.key, model.exporter.outputSize($0.value, recipeA)) })

        t0 = ContinuousClock.now
        press?(recipeA, folderA)
        r.check(run.isRunning, "the page's Export begins a batch")
        // Sampled from the press: one of these exports takes about half a second.
        var drewRunning = false
        let watchA = await watched(model) {
            if !drewRunning, run.lines.count > 1, case .running = run.lines[1].state {
                drewRunning = true
                snapshot("page-running", out: out)
            }
            return false
        }
        let batchA = ms(since: t0)
        try? await Task.sleep(for: .milliseconds(400))
        snapshot("page-finished", out: out)

        var filesA: [[String: Any]] = []
        for line in run.lines {
            var f: [String: Any] = ["name": line.name, "state": "\(line.state)"]
            if let b = line.began, let e = line.ended { f["began_s"] = round3(b.timeIntervalSince(watchA.firstSeen)); f["ended_s"] = round3(e.timeIntervalSince(watchA.firstSeen)) }
            if case .saved(let url) = line.state {
                let back = readBack(url)
                f["file"] = url.lastPathComponent
                f["read_back"] = back
                let source = chosen.first { (line.name as NSString).deletingPathExtension == ($0.lastPathComponent as NSString).deletingPathExtension }?.lastPathComponent ?? ""
                if let want = expectA[source] {
                    f["planned"] = [want.width, want.height]
                    r.check(back["width"] as? Int == want.width && back["height"] as? Int == want.height,
                            "A: \(url.lastPathComponent) is the planned \(want.width) × \(want.height) (read \(back["width"] ?? "?") × \(back["height"] ?? "?"))")
                }
                r.check(max(back["width"] as? Int ?? 0, back["height"] as? Int ?? 0) == 2048, "A: \(url.lastPathComponent) is 2,048 px on its long edge")
                r.check(back["type"] as? String == UTType.jpeg.identifier, "A: \(url.lastPathComponent) is a JPEG")
                r.check(back["depth"] as? Int == 8, "A: \(url.lastPathComponent) is 8 bits a channel")
                r.check((back["profile"] as? String)?.contains("P3") == true, "A: \(url.lastPathComponent) carries Display P3 (\(back["profile"] ?? "none"))")
                r.check(back["complete"] as? Bool == true, "A: \(url.lastPathComponent) is whole")
                r.check(url.deletingLastPathComponent().standardizedFileURL.path == folderA.standardizedFileURL.path, "A: \(url.lastPathComponent) is in the chosen folder")
            }
            filesA.append(f)
        }
        let listedA = ((try? fm.contentsOfDirectory(atPath: folderA.path)) ?? []).sorted()
        r.step("A: five chosen, exported one at a time into a folder", batchA, [
            "recipe": "JPEG · Display P3 · 2048 long edge · q90", "lines": filesA, "folder": listedA,
            "jobs_at_once_most": watchA.most, "jobs_in_turn": watchA.facts, "run_most_at_once": run.mostAtOnce,
            "summary": "saved \(run.saved) of \(run.lines.count); problems: \(run.problems.map { "\($0.name): \($0.problem ?? "")" })",
        ])
        r.check(run.saved == 3, "A: the three readable pictures are saved (\(run.saved))")
        r.check(run.lines.count == 5, "A: every chosen picture has its line (\(run.lines.count))")
        r.check(run.lines.first { $0.name == away }.map { if case .leftOut = $0.state { true } else { false } } == true,
                "A: the picture whose file went before the page is said (left out)")
        let unreadableLine = run.lines.first { ($0.name as NSString).deletingPathExtension == (unreadable as NSString).deletingPathExtension }
        r.check(unreadableLine.map { if case .failed = $0.state { true } else { false } } == true,
                "A: the picture whose original went after its frame is said, not saved (\(unreadableLine.map { "\($0.state)" } ?? "no line"))")
        r.check(watchA.most == 1, "A: never two of the batch's jobs under way at once (\(watchA.most))")
        r.check(watchA.order.count >= 3 && watchA.inTurn, "A: each job ends before the next begins (\(watchA.order.count) seen)")
        let went = run.lines.filter { $0.frameID != nil }
        let timed = went.compactMap { l in l.began.flatMap { b in l.ended.map { (b, $0) } } }
        r.check(timed.count >= 3 && zip(timed, timed.dropFirst()).allSatisfy { $0.1 <= $1.0 },
                "A: each picture ended before the next began (\(timed.count) timed)")
        r.check((try? Data(contentsOf: clash)) == clashBytes, "A: the file already in the folder is untouched")
        let firstStem = (chosen[0].lastPathComponent as NSString).deletingPathExtension
        r.check(listedA.contains("\(firstStem)-2.jpg"), "A: the clashing name is saved as \(firstStem)-2.jpg")
        r.check(!listedA.contains { $0.hasSuffix(".spkpart") }, "A: no part of a file is left in the folder")
        r.check(listedA.count == 4, "A: the folder holds the old file and three exports (\(listedA.count))")

        // ---- B. Stop half way. ----
        let readable = [chosen[0], chosen[1], chosen[3]].compactMap { frameOf[$0.lastPathComponent]?.id }
        let recipeB = ExportRecipe(format: .tiff, size: .longEdge(3000), colour: .proPhoto, destination: .files)
        let folderB = out.appending(path: "exports-B")
        try? fm.createDirectory(at: folderB, withIntermediateDirectories: true)
        t0 = ContinuousClock.now
        let begunB = run.start(readable, recipe: recipeB, folder: folderB, exporter: model.exporter)   // what the page's Export calls
        r.check(begunB, "B: a batch of three begins")
        var atStop = ""
        let watchB = await watched(model) {
            guard run.lines.count == 3, case .saved = run.lines[0].state, case .running(let p) = run.lines[1].state, p.fraction > 0.05 else { return false }
            atStop = "first saved; second under way at \(Int(p.fraction * 100)) %"
            return true
        }
        let listedB = ((try? fm.contentsOfDirectory(atPath: folderB.path)) ?? []).sorted()
        var backB: [String: Any] = [:]
        if case .saved(let url)? = run.lines.first?.state { backB = readBack(url) }
        r.step("B: a 16-bit TIFF batch of three, stopped half way", ms(since: t0), [
            "stopped_when": atStop, "lines": run.lines.map { "\($0.name): \($0.state)" }, "folder": listedB,
            "first_read_back": backB, "jobs_at_once_most": watchB.most,
        ])
        r.check(!atStop.isEmpty, "B: Stop was pressed while the second picture was under way")
        r.check(run.saved == 1 && run.lines.dropFirst().allSatisfy { $0.state == .stopped }, "B: one saved, the rest stopped")
        r.check(listedB.count == 1, "B: the folder holds only the finished picture (\(listedB))")
        r.check(backB["complete"] as? Bool == true && backB["depth"] as? Int == 16, "B: the finished picture is whole, 16 bits a channel")
        r.check(backB["type"] as? String == UTType.tiff.identifier, "B: it is a TIFF")
        r.check((backB["profile"] as? String).map { $0.contains("ROMM") || $0.contains("ProPhoto") } == true, "B: it carries ProPhoto (\(backB["profile"] ?? "none"))")
        r.check(max(backB["width"] as? Int ?? 0, backB["height"] as? Int ?? 0) == 3000, "B: it is 3,000 px on its long edge")

        // ---- C. Develop's one picture: the old path, then the page. ----
        browser.exportAsked = false
        try? await Task.sleep(for: .seconds(1))
        guard let develop = frameOf[chosen[1].lastPathComponent] else { return ["passed": r.failures.isEmpty, "steps": r.steps, "failures": r.failures] }
        let recipeC = ExportRecipe(format: .jpeg, size: .megapixels(12), colour: .sRGB, destination: .files)
        // The old path: the service's batch, whose file the window's Exporting sheet hands to the system's browser.
        t0 = ContinuousClock.now
        model.exporter.start([develop.id], recipe: recipeC)
        _ = await until(300) { !model.exporter.isExporting }
        let oldFolder = out.appending(path: "old-path")
        try? fm.createDirectory(at: oldFolder, withIntermediateDirectories: true)
        var oldFile: URL?
        if let made = model.exporter.batch?.items.first?.file {
            let kept = oldFolder.appending(path: made.lastPathComponent)
            try? fm.copyItem(at: made, to: kept)
            oldFile = kept
        }
        let oldMS = ms(since: t0)
        model.exporter.clear()
        // The new path: Develop's Export button asks the router for `.export([id])`, the page answers.
        let shownC = pagesShown.count
        model.router.present(.export([develop.id]))
        let appearedC = await until(30) { pagesShown.count > shownC }
        try? await Task.sleep(for: .milliseconds(600))
        snapshot("page-develop", out: out)
        r.check(appearedC && pagesShown.last == 1, "C: Develop's Export opens the Mac page with its one picture")
        let folderC = out.appending(path: "exports-C")
        try? fm.createDirectory(at: folderC, withIntermediateDirectories: true)
        t0 = ContinuousClock.now
        press?(recipeC, folderC)
        _ = await until(5, every: 20) { run.isRunning }
        _ = await watched(model)
        var newFile: URL?
        if case .saved(let url)? = run.lines.first?.state { newFile = url }
        let newMS = ms(since: t0)
        var compare: [String: Any] = [:]
        if let oldFile, let newFile {
            let a = readBack(oldFile), b = readBack(newFile)
            compare = ["old": a, "new": b, "same_bytes": (try? Data(contentsOf: oldFile)) == (try? Data(contentsOf: newFile))]
            let diff = pixelDifference(oldFile, newFile)
            compare["pixels"] = diff
            for key in ["type", "width", "height", "depth", "profile"] {
                r.check(String(describing: a[key] ?? "") == String(describing: b[key] ?? ""), "C: old and new agree on \(key) (\(a[key] ?? "?") / \(b[key] ?? "?"))")
            }
            r.check(diff["max"] as? Int == 0, "C: old and new have the same pixels (max difference \(diff["max"] ?? "?"))")
            r.check(oldFile.lastPathComponent == newFile.lastPathComponent, "C: the same file name (\(oldFile.lastPathComponent) / \(newFile.lastPathComponent))")
        } else {
            r.check(false, "C: both paths made a file (old \(oldFile != nil), new \(newFile != nil))")
        }
        r.step("C: Develop's one picture, old path and page", oldMS + newMS, ["old_ms": round3(oldMS), "page_ms": round3(newMS), "compare": compare])
        model.router.dismissAllSheets()
        try? await Task.sleep(for: .milliseconds(500))

        // ---- D. The estimate and the name (2026-11-11): every format at full size, each file against what the
        //      page estimated for it (`ExportEstimate`), and 1.x's naming on the JPEG (issue #111). ----
        var naming = ExportRecipe.Naming.withStocks
        naming.toggle(.date)
        var recipesD = [ExportRecipe(format: .jpeg, size: .full, colour: .displayP3, destination: .files),
                        ExportRecipe(format: .heif, size: .full, colour: .displayP3, destination: .files),
                        ExportRecipe(format: .png, size: .full, colour: .sRGB, destination: .files),
                        ExportRecipe(format: .tiff, size: .full, colour: .proPhoto, destination: .files),
                        ExportRecipe(format: .jpeg, size: .longEdge(2048), colour: .sRGB, destination: .files),
                        ExportRecipe(format: .jpeg, size: .full, colour: .sRGB, destination: .files),
                        ExportRecipe(format: .jpeg, size: .full, colour: .sRGB, destination: .files),
                        ExportRecipe(format: .heif, size: .full, colour: .displayP3, destination: .files),
                        ExportRecipe(format: .heif, size: .full, colour: .displayP3, destination: .files),
                        ExportRecipe(format: .jpeg, size: .longEdge(960), colour: .sRGB, destination: .files)]
        recipesD[0].quality = 95; recipesD[0].naming = naming
        recipesD[1].quality = 80
        recipesD[4].quality = 70
        // The rest are the estimate's: lossy files at full size over the quality range.
        recipesD[5].quality = 80
        recipesD[6].quality = 60
        recipesD[7].quality = 95
        recipesD[8].quality = 60
        recipesD[9].quality = 80
        var estimates: [[String: Any]] = []
        for (i, recipe) in recipesD.enumerated() {
            let folder = out.appending(path: "exports-D\(i)-\(recipe.format.rawValue)")
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            t0 = ContinuousClock.now
            let begun = run.start(readable, recipe: recipe, folder: folder, exporter: model.exporter)
            r.check(begun, "D\(i): a \(recipe.format.rawValue) batch begins")
            _ = await watched(model)
            for line in run.lines {
                guard case .saved(let url) = line.state, let id = line.frameID, let f = model.library.frame(id),
                      let source = (f.shownDevelop?.picture ?? f.picture).fileURL else { continue }
                let prepared = model.exporter.prepared(f, recipe)
                let made = prepared.plan.output
                let actual = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                let guess = await ExportEstimate.bytes(source: source, metadataFrom: prepared.source,
                                                       recipe: recipe, output: made) ?? 0
                let ratio = actual > 0 ? Double(guess) / Double(actual) : 0
                estimates.append(["recipe": "\(recipe.format.rawValue) \(recipe.size.title) q\(recipe.quality)", "file": url.lastPathComponent,
                                  "pixels": made.width * made.height, "actual": actual, "estimate": guess, "ratio": round3(ratio)])
                NSLog("[estimate] %@ %@ q%d %dx%d actual %d estimate %lld ratio %.3f", recipe.format.rawValue, recipe.size.title,
                      recipe.quality, made.width, made.height, actual, guess, ratio)
                // Held for the cameras the estimate was measured on (45.4 and 24 MP NEFs and ARWs, 2026-11-11); any other's is
                // said. R0030032.DNG's HEIF at q60 is 1.27×, TG-7_UWAG0002.ORF's 1.4–2.0× (soft, under water).
                let about = "D\(i): \(url.lastPathComponent): the estimate within the page's \"about\" (\(round3(ratio))× the file)"
                if ["nef", "arw"].contains(f.picture.fileURL?.pathExtension.lowercased() ?? "") {
                    r.check(ratio > 0.75 && ratio < 1.25, about)
                } else if !(ratio > 0.75 && ratio < 1.25) {
                    print("export-check: look: not \(about)")
                }
                if i == 0 {
                    let want = recipe.fileName(StockCatalog.shared.namingContext(originalName: f.stem, params: f.edit.params))
                    r.check(url.lastPathComponent == want, "D0: the file is named as the recipe's naming makes it (\(url.lastPathComponent) / \(want))")
                }
            }
            r.step("D\(i): \(recipe.format.rawValue) at \(recipe.size.title)", ms(since: t0), ["lines": run.lines.map { "\($0.name): \($0.state)" }])
        }
        r.step("D: estimates", 0, ["files": estimates])

        // A Share keeps its encoded file until the sheet is done with it. Opening another
        // export service must leave that file alone even when both use the same temp directory.
        if let first = readable.first {
            let share = ExportRecipe(format: .png, size: .full, colour: .sRGB, destination: .share)
            r.check(run.start([first], recipe: share, folder: nil, exporter: model.exporter),
                    "E: the PNG share begins")
            _ = await watched(model)
            if let file = run.shareFiles.first, let folder = model.exporter.batch?.folder {
                let before = readBack(file)
                r.check(before["complete"] as? Bool == true, "E: the PNG reads back before another service starts")
                _ = ExportService(library: model.library, scheduler: model.scheduler)
                let removed = await until(2) { !fm.fileExists(atPath: file.path) }
                r.check(!removed && (readBack(file)["complete"] as? Bool == true),
                        "E: starting another export service leaves the first share readable")
                await checkAgentPreview(model, r, picture: rows[0], share: file, work: work)
                model.exporter.clear()
                let cleared = await until(2) { !fm.fileExists(atPath: folder.path) }
                r.check(cleared, "E: dismissing the share removes its own temporary directory")
                r.step("E: share file ownership", 0, ["share": before, "removedByAnotherService": removed, "cleared": cleared])
            } else {
                r.check(false, "E: the PNG share produced a file")
            }
        }

        // ---- F. Stop and a new batch while the LUT list is still being read (a launch's first seconds): the stopped
        //      batch's worker is waiting for the list (`ExportService.run`), and must end there, never submit its job. ----
        if readable.count >= 2 {
            let first = readable[0], next = readable[1]
            let recipeF = ExportRecipe(format: .jpeg, size: .longEdge(1024), colour: .sRGB, destination: .files)
            let before = Set(model.scheduler.snapshots.map(\.id))
            t0 = ContinuousClock.now
            LUTLibrary.shared.beginLoadingForCheck()
            model.exporter.start([first], recipe: recipeF)
            // Brought, held to its file and its lens resolved in well under a second (a local NEF); then it waits.
            try? await Task.sleep(for: .seconds(1))
            let early = model.scheduler.snapshots.contains { !before.contains($0.id) && $0.job.frameID == first }
            model.exporter.stop()
            model.exporter.start([next], recipe: recipeF)
            var ghost = false
            let end = Date().addingTimeInterval(3)
            while Date() < end {
                ghost = ghost || model.scheduler.snapshots.contains { !before.contains($0.id) && $0.job.frameID == first }
                try? await Task.sleep(for: .milliseconds(10))
            }
            await LUTLibrary.shared.load()
            _ = await until(120) { !model.exporter.isExporting }
            let item = model.exporter.batch?.items.first
            r.step("F: Stop and a new batch while the LUTs are read", ms(since: t0),
                   ["first_submitted_before_stop": early, "first_submitted_after_stop": ghost, "next": "\(item.map { "\($0.state)" } ?? "none")"])
            r.check(!early, "F: the first batch was still waiting for the LUT list when it was stopped")
            r.check(!ghost, "F: the stopped batch submits no job after Stop")
            r.check(item?.id == next && item?.state == .done, "F: the new batch's picture is made (\(item.map { "\($0.state)" } ?? "none"))")
            model.exporter.clear()
        }

        await checkAgentGeometry(model, r, work: work)
        r.step("pages", 0, ["shown": pagesShown])
        return ["steps": r.steps, "failures": r.failures, "passed": r.failures.isEmpty,
                "written": ISO8601DateFormatter().string(from: Date())]
    }

    private static func checkAgentPreview(_ model: AppServices, _ report: Report, picture: MacImage, share: URL, work: URL) async {
        let access = model.settings.agentAccess
        model.settings.agentAccess = true
        defer { model.settings.agentAccess = access }

        let executor = AgentExecutor(model: model)
        let image = JSONValue.string(AgentExecutor.idText(picture.id))
        let refusedFolder = work.appending(path: "refused-preview")
        let refused = await executor.reply("render_preview", [
            "image": "unknown", "path": .string(refusedFolder.appending(path: "preview.jpg").path),
        ])
        report.check(refused["refused"] == true && !FileManager.default.fileExists(atPath: refusedFolder.path),
                     "E: an agent preview rejects a destination before making its folder")

        let batch = model.exporter.batch
        let lines = MacExportRun.shared.lines
        let preview = await executor.reply("render_preview", ["image": image, "max_edge": 512, "include_base64": false])
        let result = preview["result"]
        report.check(preview["ok"] == true && (result?["bytes"]?.number ?? 0) > 0
                     && result?["file"] == nil && result?["image_base64"] == nil,
                     "E: a metadata-only agent preview returns bytes without a file or image data")
        report.check(model.exporter.batch == batch && MacExportRun.shared.lines == lines && readBack(share)["complete"] as? Bool == true,
                     "E: the agent preview leaves the previous export result and share file intact")
    }

    private static func checkAgentGeometry(_ model: AppServices, _ report: Report, work: URL) async {
        let folder = work.appending(path: "AgentGeometry")
        let url = folder.appending(path: "raster.jpg")
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 320))
        let jpeg = renderer.jpegData(withCompressionQuality: 0.9) { context in
            context.cgContext.setFillColor(UIColor.gray.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
        }
        let store = model.macLibrary
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try jpeg.write(to: url)
            _ = try await store.open(folder)
            await store.loadAll()
        } catch {
            report.check(false, "G: open the agent geometry fixture: \(error)")
            return
        }
        guard let raster = store.images.first(where: { $0.fileName == url.lastPathComponent && $0.kind == .raster }) else {
            report.check(false, "G: the generated JPEG is listed as a raster")
            return
        }
        let access = model.settings.agentAccess
        model.settings.agentAccess = true
        defer { model.settings.agentAccess = access }
        let executor = AgentExecutor(model: model)
        let image = JSONValue.string(AgentExecutor.idText(raster.id))
        let refused = await executor.reply("set_geometry", ["image": image, "target": "develop", "vertical": 3])
        report.check(refused["refused"] == true && refused["error"]?.string?.contains("RAW") == true,
                     "G: AgentExecutor refuses perspective on JPEG")

        for field in ["temperature", "lens_correction"] {
            let value: JSONValue = field == "temperature" ? 4000 : true
            let decode = await executor.reply("set_decode", .object(["image": image, field: value]))
            report.check(decode["refused"] == true && decode["error"]?.string?.contains("RAW") == true,
                         "G: AgentExecutor refuses \(field) on JPEG")
        }
        report.check(store.images.first(where: { $0.id == raster.id })?.develop?.frameID == nil,
                     "G: the refused calls made no frame")

        let crop: JSONValue = ["x": 0.1, "y": 0.1, "width": 0.8, "height": 0.5]
        let changed = await executor.reply("set_geometry", [
            "image": image, "crop": crop, "aspect": "square", "quarter_turns": 1,
        ])
        report.check(changed["ok"] == true, "G: the agent applies a constrained crop and quarter turn")
        let preview = await executor.reply("render_preview", ["image": image, "max_edge": 256])
        let data = preview["result"]?["image_base64"]?.string.flatMap { Data(base64Encoded: $0) }
        let jpegSource = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
        let decoded = jpegSource.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        report.check(decoded.map { abs($0.width - $0.height) <= 2 && max($0.width, $0.height) <= 256 } == true,
                     "G: the actual preview JPEG shows the constrained print crop at the requested size")

        guard let frameID = store.images.first(where: { $0.id == raster.id })?.develop?.frameID else {
            report.check(false, "G: the edited raster has a frame for the film-edge check")
            return
        }
        model.change(frameID, as: .elsewhere, .agent) { $0.filmEdge.active = true }
        // Asked at once, while the develop there is to show still has the shape without the film: the ratio must be of
        // the finished picture with its edge.
        let edged = await executor.reply("set_geometry", ["image": image, "reset": true, "crop": crop, "aspect": "square"])
        let square = edged["result"]?["print_crop"]?["crop"]
        _ = await executor.reply("set_geometry", ["image": image, "reset": true])
        let whole = await executor.reply("render_preview", ["image": image, "max_edge": 1024, "include_base64": false])
        let sides = [square?["width"]?.number, whole["result"]?["width"]?.number,
                     square?["height"]?.number, whole["result"]?["height"]?.number].compactMap { $0 }
        report.check(sides.count == 4 && abs(sides[0] * sides[1] / max(sides[2] * sides[3], 1) - 1) < 0.01,
                     "G: a square print crop asked right after the film edge is square on the finished picture (\(sides))")
        let framed = await executor.reply("set_geometry", ["image": image, "target": "develop", "crop": crop])
        let framing = framed["result"]?["film_framing"]?["crop"]
        report.check(framed["ok"] == true && framing?.object != nil
                     && framed["result"]?["geometry"] == changed["result"]?["geometry"],
                     "G: a Develop crop under a film edge changes the gate framing, not the source crop")
        let ratio = await executor.reply("set_geometry", ["image": image, "target": "develop", "aspect": "square"])
        report.check(ratio["refused"] == true, "G: the agent cannot change the aspect of a fixed film gate")
    }

    // MARK: reading back

    nonisolated private static func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }

    /// A file as ImageIO reads it: its kind, pixels, depth, profile, and whether it decodes whole.
    static func readBack(_ url: URL) -> [String: Any] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return ["readable": false] }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        let bytes = image?.dataProvider?.data.map { CFDataGetLength($0) } ?? 0
        let needed = image.map { $0.bytesPerRow * $0.height } ?? Int.max
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return ["type": CGImageSourceGetType(src) as String? ?? "", "width": w, "height": h,
                "depth": props[kCGImagePropertyDepth] as? Int ?? 0, "profile": props[kCGImagePropertyProfileName] as? String ?? "",
                "complete": CGImageSourceGetStatus(src) == .statusComplete && image != nil && bytes >= needed,
                "bytes": size]
    }

    /// Two pictures of one size drawn into the same 8-bit RGBA space: how far apart their numbers are.
    static func pixelDifference(_ a: URL, _ b: URL) -> [String: Any] {
        func pixels(_ url: URL) -> (Int, Int, [UInt8])? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let w = image.width, h = image.height
            var data = [UInt8](repeating: 0, count: w * h * 4)
            let drawn = data.withUnsafeMutableBytes { buf -> Bool in
                guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            return drawn ? (w, h, data) : nil
        }
        guard let pa = pixels(a), let pb = pixels(b) else { return ["error": "not readable"] }
        guard pa.0 == pb.0, pa.1 == pb.1 else { return ["error": "sizes differ"] }
        var most = 0, differing = 0
        for i in pa.2.indices {
            let d = abs(Int(pa.2[i]) - Int(pb.2[i]))
            if d > 0 { differing += 1; most = max(most, d) }
        }
        return ["max": most, "values_differing": differing, "values": pa.2.count]
    }

    /// The page in front, drawn as the window holds it, to `<dir>/<name>.png`.
    static func snapshot(_ name: String, out: URL) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return }
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let view = top?.view, view.bounds.width > 0 else { return }
        let picture = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try? picture.pngData()?.write(to: out.appending(path: "\(name).png"))
    }
}

#endif
