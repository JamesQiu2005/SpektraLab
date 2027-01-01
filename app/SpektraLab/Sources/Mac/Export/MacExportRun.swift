//  MacExportRun.swift — a Mac export batch: one picture at a time, each into the folder chosen once.
//
//  The owner, 2026-10-24: "sequential batch export should also be there" (on the one Mac export page,
//  `MacExportPage`). The batch is the window's own `ExportService` batch — one scheduler job per frame,
//  each developed again from its original at the recipe's size, the next not begun until the one before
//  has ended (`ExportService.run` awaits each job's outcome) — so nothing here is a second way to make
//  a file. What the Mac adds is where the files go and what is said of each:
//
//  - **Save to Files is a folder, chosen once for the batch** (Finder's open panel, on the page). On the
//    window the files wait in the batch's folder until the system's "save to" browser is handed them all
//    at the end; on the Mac each file is put into the chosen folder **as its picture finishes**, so a
//    batch stopped half way leaves the pictures it finished, each one whole.
//  - **A file never lands under its name half written, and never over another.** It is copied in under
//    a hidden name (`.<uuid>.spkpart`) and renamed to its own with `RENAME_EXCL`: a name the folder has
//    already is "-2", "-3", as the batch names two frames of one name (`ExportService.free`).
//  - **One picture that fails is said, and the rest go on**: a picture that could not be made a frame
//    (its disk away, its file gone) is a line of its own from the start; a frame whose original cannot
//    be read, or whose file could not be put in the folder, is said on its line.
//  - **Share** keeps the window's way: the batch's files, all of them, to the system's share sheet when the
//    batch has ended.
//
//  It outlives the page: closing the page during a batch leaves the batch running, as closing the window's
//  Exporting sheet does, and its files still reach the folder. A Files batch's result outlives it too (PR #159):
//  the page opened again for the same pictures says what the last batch came to, its format and colour space, and
//  every picture that did not go; a Share batch's is cleared when the page opens.

import Darwin
import Foundation
import Observation
import ImageIO

@MainActor
@Observable
final class MacExportRun {
    static let shared = MacExportRun()

    struct Line: Identifiable, Equatable {
        enum State: Equatable {
            /// Not begun; why it waits, in the page's words ("" in the queue).
            case waiting(String)
            case running(RenderProgress)
            /// Its file: in the chosen folder (Files), or the batch's own (Share).
            case saved(URL)
            case stopped
            /// It went, and no file came of it: why.
            case failed(String)
            /// It never went: why (its disk is away, its file is gone).
            case leftOut(String)
        }
        let id: Int
        /// Its frame; nil for a picture that never became one.
        let frameID: LibraryFrame.ID?
        /// The file's name (the batch's, unique in it), or the picture's own for one left out.
        var name: String
        var state: State
        /// When it was first seen under way, and when it ended (for the check: one after another).
        var began: Date?
        var ended: Date?
        /// The LUT its file was made without, its table missing when the file started (`ExportService.Item.withoutLUT`).
        var withoutLUT: String?
        var blockedLUT: LUTReference?
        var second = false
        var details: FileDetails?

        var isEnded: Bool {
            switch state {
            case .waiting, .running: false
            default: true
            }
        }
        var problem: String? {
            switch state {
            case .failed(let why), .leftOut(let why): why
            default: nil
            }
        }
    }

    /// A picture the page could not make a frame of, and why.
    struct LeftOut: Equatable {
        var name: String
        var why: String
    }

    private(set) var lines: [Line] = []
    /// The page's pictures the batch was begun from (PR #159): a Files batch's result, kept once it has ended, is shown
    /// again only on a page opened for the same pictures (`MacExportScreen.showsRun`). Empty for a check's batch.
    private(set) var pictureIDs: Set<MacImage.ID> = []
    private(set) var recipe: ExportRecipe?
    /// The sheet each picture is laid on (Print Layout); nil for File's pictures alone.
    private(set) var layout: PrintLayout?
    /// Where Files puts each picture; nil for Share.
    private(set) var folder: URL?
    private(set) var isRunning = false {
        didSet {
            if isRunning {
                runID = UUID()
            } else {
                for waiter in receiptWaiters { waiter.resume(returning: lines) }
                receiptWaiters.removeAll()
            }
        }
    }
    @ObservationIgnored private var runID = UUID()
    @ObservationIgnored private var receiptWaiters: [CheckedContinuation<[Line], Never>] = []

    /// Return exactly the lines of the batch the agent began, even if a
    /// person starts another before the agent resumes. Clear only our own.
    func consumeAgentReceipt() async -> [Line] {
        let token = runID
        let receipt: [Line]
        if isRunning {
            receipt = await withCheckedContinuation { receiptWaiters.append($0) }
        } else {
            receipt = lines
        }
        if token == runID { reset() }
        return receipt
    }
    /// Stop was asked: what is under way is cancelled and nothing more is begun.
    private(set) var stopping = false
    /// The batch's files once it has ended, for Share's sheet.
    private(set) var shareFiles: [URL] = []
    /// How many of the batch's jobs the scheduler held under way at once, at the most (the check's).
    private(set) var mostAtOnce = 0

    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private weak var exporter: ExportService?

    /// The batch's pictures (those with a frame), in order: the first lines.
    private var batchCount: Int { lines.filter { $0.frameID != nil }.count }
    var saved: Int { lines.filter { if case .saved = $0.state { true } else { false } }.count }
    var problems: [Line] { lines.filter { $0.problem != nil } }
    var wasStopped: Bool { lines.contains { $0.state == .stopped } }
    var isFinished: Bool { !isRunning && !lines.isEmpty }
    /// The line under way, else the first not begun.
    var current: Line? {
        lines.first { if case .running = $0.state { true } else { false } } ?? lines.first { !$0.isEnded }
    }
    /// The batch so far, 0…1: the pictures ended and the share of the one under way.
    var fraction: Double {
        let n = batchCount
        guard n > 0 else { return 0 }
        let ended = lines.filter { $0.frameID != nil && $0.isEnded }.count
        var now = 0.0
        if case .running(let p)? = current?.state { now = p.fraction }
        return min(1, (Double(ended) + now) / Double(n))
    }
    /// "3 of 12": the picture under way, of the batch's.
    var countText: String {
        let n = batchCount
        let at = lines.prefix(n).lazy.filter(\.isEnded).count
        return L("\(min(at + 1, n)) of \(n)")
    }

    /// Files are rendered by recipe, but reviewed side by side in the original selection order.
    var receipts: [Line] {
        guard companion != nil else { return lines }
        let count = batchCount / 2
        return (0..<count).flatMap { [lines[$0], lines[$0 + count]] } + lines.dropFirst(2 * count)
    }

    func line(for frame: LibraryFrame.ID) -> Line? {
        guard companion != nil else { return lines.first { $0.frameID == frame } }
        let matches = lines.filter { $0.frameID == frame }
        return matches.first { $0.problem != nil } ?? matches.first { !$0.isEnded } ?? matches.last
    }

    private(set) var companion: ExportRecipe?
    private var strictDelivery = false
    @ObservationIgnored private var expectedEdits: [LibraryFrame.ID: ExportEditSnapshot] = [:]
    private var pending: [Int] = []

    func specification(for line: Line) -> ExportRecipe? {
        line.second ? companion : recipe
    }

    /// Freeze both recipes and their output names together. One scheduler pass per format
    /// keeps the memory budget, Stop and progress of a normal Files export.
    @discardableResult
    func startPair(_ frames: [LibraryFrame.ID], leftOut: [LeftOut] = [], recipe first: ExportRecipe,
                   also second: ExportRecipe, folder: URL, exporter: ExportService,
                   pictureIDs: Set<MacImage.ID> = [], requireLUTs: Bool = false) -> Bool {
        guard !isRunning, !exporter.isExporting, !MacBatchDevelop.shared.isRunning,
              !frames.isEmpty, Set(frames).count == frames.count,
              first.destination == .files, second.destination == .files,
              !first.isRefused, !second.isRefused,
              Set([first.format, second.format]) == [.jpeg, .tiff] else { return false }
        let date = Date()
        let plans = [first, second].map { exporter.plannedItems(frames, recipe: $0, on: date) }
        guard plans.allSatisfy({ $0.map(\.id) == frames }) else { return false }
        self.recipe = first
        companion = second
        strictDelivery = requireLUTs
        expectedEdits = exporter.edits(for: frames)
        self.folder = folder
        self.pictureIDs = pictureIDs
        layout = nil
        shareFiles = []
        lines = plans.enumerated().flatMap { pass, items in
            items.enumerated().map { n, item in
                Line(id: pass * frames.count + n, frameID: item.id, name: item.fileName,
                     state: .waiting(""), second: pass == 1)
            }
        }
        let slots = Array(lines.indices)
        for omitted in leftOut {
            lines.append(Line(id: lines.count, frameID: nil, name: omitted.name, state: .leftOut(omitted.why)))
        }
        return deliver(slots, exporter: exporter)
    }

    var retryable: [Int] {
        guard isFinished, companion != nil else { return [] }
        return lines.indices.filter { i in
            if case .failed = lines[i].state { return lines[i].blockedLUT == nil }
            return lines[i].state == .stopped
        }
    }

    @discardableResult
    func retryDelivery(exporter: ExportService) -> Bool {
        deliver(retryable, exporter: exporter)
    }

    private func deliver(_ slots: [Int], exporter: ExportService) -> Bool {
        guard !slots.isEmpty, !isRunning, !exporter.isExporting, !MacBatchDevelop.shared.isRunning else { return false }
        self.exporter = exporter
        mostAtOnce = 0
        isRunning = true
        stopping = false
        pending = slots
        for i in slots {
            lines[i].state = .waiting("")
            lines[i].began = nil
            lines[i].ended = nil
            lines[i].withoutLUT = nil
        }
        advance(exporter)
        return true
    }

    private func advance(_ exporter: ExportService) {
        while let first = pending.first, let spec = specification(for: lines[first]) {
            let slots = pending.filter { lines[$0].second == lines[first].second }
            pending.removeAll { lines[$0].second == lines[first].second }
            let frames = slots.compactMap { lines[$0].frameID }
            var restored: [LibraryFrame.ID: LUTReference] = [:]
            for i in slots {
                if let id = lines[i].frameID { restored[id] = lines[i].blockedLUT }
            }
            exporter.start(frames, recipe: spec, sheet: layout, requireLUTs: strictDelivery, restored: restored, expectedEdits: expectedEdits)
            // Missing frames are omitted by the service. Never shift the next file into their slot.
            let available = Set(exporter.batch?.items.map(\.id) ?? [])
            let live = slots.filter { i in
                if exporter.isExporting, let id = lines[i].frameID, available.contains(id) { return true }
                lines[i].state = .failed(L("Could not develop"))
                lines[i].ended = Date()
                return false
            }
            if !live.isEmpty, let token = exporter.batch?.token {
                let changes = exporter.batchChanges()
                watcher = Task { [weak self] in await self?.watch(exporter, token: token, slots: live, changes: changes) }
                return
            }
        }
        isRunning = false
    }

    /// Share owns temporary files only until the next batch. Only a Files receipt can be resumed.
    func restoredSlots(in library: FrameCatalog) -> [Int] {
        guard isFinished, recipe?.destination == .files else { return [] }
        return lines.indices.filter { i in
            guard let ref = lines[i].blockedLUT, let id = lines[i].frameID,
                  let edit = library.frame(id)?.edit, expectedEdits[id]?.edit == edit,
                  edit.requiredExportLUT?.id == ref.id,
                  case .available = LUTLibrary.shared.state(of: ref) else { return false }
            return true
        }
    }

    @discardableResult
    func retryRestoredLUTs(in library: FrameCatalog, exporter: ExportService) -> Bool {
        deliver(restoredSlots(in: library), exporter: exporter)
    }

    // MARK: running

    /// Begins a batch of `frames`, in order. Files needs `folder`. False when nothing was begun: a batch
    /// under way already, no folder for Files, or the service refused it (`ExportService.start`).
    @discardableResult
    func start(_ frames: [LibraryFrame.ID], leftOut: [LeftOut] = [], recipe: ExportRecipe, folder: URL?,
               exporter: ExportService, sheet layout: PrintLayout? = nil, pictureIDs: Set<MacImage.ID> = [],
               requireLUTs: Bool = false) -> Bool {
        // One batch at a time (DESIGN 2.5.0 §5): an export waits for Develop with Defaults, as it waits for another export.
        guard !isRunning, !exporter.isExporting, !MacBatchDevelop.shared.isRunning, !frames.isEmpty else { return false }
        if recipe.destination == .files, folder == nil { return false }
        // Print Layout (DESIGN 2.5.0 §8.2): one sheet a picture, the same batch, lines, Stop and folder as File's.
        let snapshots = requireLUTs ? exporter.edits(for: frames) : [:]
        exporter.start(frames, recipe: recipe, sheet: layout, requireLUTs: requireLUTs, expectedEdits: snapshots)
        // A refused batch leaves nothing under way: the service says so in its log, the page by its button.
        guard exporter.isExporting, let batch = exporter.batch else { return false }
        self.exporter = exporter
        self.pictureIDs = pictureIDs
        self.recipe = recipe
        companion = nil
        strictDelivery = requireLUTs
        expectedEdits = snapshots
        self.layout = layout
        self.folder = recipe.destination == .files ? folder : nil
        shareFiles = []
        stopping = false
        mostAtOnce = 0
        var made = batch.items.enumerated().map { i, item in
            Line(id: i, frameID: item.id, name: item.fileName, state: .waiting(""))
        }
        for (k, l) in leftOut.enumerated() {
            made.append(Line(id: batch.items.count + k, frameID: nil, name: l.name, state: .leftOut(l.why)))
        }
        lines = made
        isRunning = true
        let token = batch.token
        watcher?.cancel()
        let changes = exporter.batchChanges(), slots = Array(batch.items.indices)
        watcher = Task { [weak self] in await self?.watch(exporter, token: token, slots: slots, changes: changes) }
        Log.note(.export, "mac batch", ["pictures": batch.items.count, "left_out": leftOut.count,
                                        "format": recipe.format.rawValue, "colour": recipe.colour.rawValue,
                                        "size": layout.map { "sheet \($0.paper.rawValue) at \($0.ppi) PPI" } ?? recipe.size.title,
                                        "destination": recipe.destination.rawValue])
        return true
    }

    /// Stop: the picture under way is cancelled (its file is never put in the folder), the rest are not
    /// begun, and those already in the folder stay.
    func stop() {
        guard isRunning else { return }
        stopping = true
        exporter?.stop()
    }

    /// Clears the result of a finished batch.
    func reset() {
        guard !isRunning else { return }
        lines = []
        pictureIDs = []
        recipe = nil
        companion = nil
        expectedEdits = [:]
        layout = nil
        folder = nil
        shareFiles = []
    }

    /// Follows the service's batch until it has ended and every finished file is in the folder.
    private func watch(_ exporter: ExportService, token: UUID, slots: [Int], changes: AsyncStream<Void>) async {
        guard let recipe else { return }
        #if targetEnvironment(macCatalyst)
        // A batch can be requested after the window has been covered for a while.
        // Tell macOS about the user's work through the last file placement, without
        // keeping a sleeping Mac awake. Each recipe owns its own activity.
        let process = ProcessInfo.processInfo
        let activity = process.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                             reason: "Exporting photographs")
        defer { process.endActivity(activity) }
        #endif
        for await _ in changes {
            // Another batch in the service's hands (not this page's: a harness's): this one is over.
            guard let batch = exporter.batch, batch.token == token else { break }
            let atOnce = exporter.batch?.items.filter { if case .running = $0.state { true } else { false } }.count ?? 0
            mostAtOnce = max(mostAtOnce, atOnce)
            for (i, item) in zip(slots, batch.items) {
                var line = lines[i]
                // What the file was made without is the service's record of that file, as it started.
                if line.withoutLUT != item.withoutLUT { line.withoutLUT = item.withoutLUT; lines[i].withoutLUT = item.withoutLUT }
                if case .saved = line.state { continue }
                if case .failed = line.state, line.ended != nil { continue }
                let now = Date()
                switch item.state {
                case .waiting(let why):
                    line.state = .waiting(why == .queued ? "" : L(shown: why.text))
                case .running(let p):
                    if line.began == nil { line.began = now }
                    line.state = .running(p)
                case .done:
                    if line.began == nil { line.began = now }
                    if line.ended == nil { line.ended = now }
                    guard let file = item.file else {
                        line.state = .failed(L("The file was not written"))
                        break
                    }
                    if let folder = self.folder {
                        // Into the folder now, as this picture finishes: the next is under way meanwhile.
                        lines[i] = line
                        let name = line.name
                        let format = companion == nil ? nil : specification(for: line)?.format
                        #if DEBUG
                        let folder = MacExportCheck.blockedOutput.flatMap { $0.slot == i ? $0.url : nil } ?? folder
                        #endif
                        let placed = await Task.detached(priority: .userInitiated) {
                            Result { try MacExportRun.deliverFile(file, named: name, in: folder, format: format, size: item.size) }
                        }.value
                        line = lines[i]
                        switch placed {
                        case .success(let result):
                            line.state = .saved(result.0)
                            line.details = result.1
                            line.blockedLUT = nil
                        case .failure(let error):
                            line.state = .failed(L("The file could not be written") + Fmt.dot + error.localizedDescription)
                            Log.note(.export, "mac batch: not placed", ["file": name, "error": error.localizedDescription], level: .warn)
                        }
                    } else {
                        line.state = .saved(file)
                    }
                case .stopped:
                    line.state = .stopped
                    if line.ended == nil { line.ended = now }
                case .failed(let why):
                    line.state = .failed(LibRawFailure.of(why)?.line ?? L("Could not develop"))
                    if line.ended == nil { line.ended = now }
                case .notSaved(let why):
                    line.blockedLUT = item.blockedLUT ?? line.blockedLUT
                    line.state = .failed(L("Not saved") + (why.isEmpty ? "" : Fmt.dot + L(shown: why)))
                    if line.ended == nil { line.ended = now }
                }
                if line != lines[i] { lines[i] = line }
            }
            if batch.finished, slots.allSatisfy({ lines[$0].isEnded }) {
                if recipe.destination == .share { shareFiles = batch.files }
                break
            }
        }
        // A replacement can finish the stream while the previous file is landing.
        for i in slots where !lines[i].isEnded {
            lines[i].state = .stopped
            lines[i].ended = Date()
        }
        if !pending.isEmpty {
            // The scheduler or the service can stop the batch independently
            // of the page. In that case its second recipe must not start.
            if !stopping, !Task.isCancelled, exporter.batch?.token == token,
               !slots.contains(where: { lines[$0].state == .stopped }) {
                exporter.clear()
                advance(exporter)
                return
            }
            for i in pending {
                lines[i].state = .stopped
                lines[i].ended = Date()
            }
            pending = []
        }
        if pending.isEmpty && lines.allSatisfy({ $0.problem == nil && $0.state != .stopped }) { expectedEdits = [:] }
        isRunning = false
        stopping = false
        // Files: every finished picture is in the folder, so the batch's own copies go.
        if recipe.destination == .files, exporter.batch?.token == token { exporter.clear() }
        Log.note(.export, "mac batch ended", ["saved": saved, "problems": problems.count, "stopped": wasStopped])
    }

    struct FileDetails: Equatable, Sendable {
        let size: PixelSize
        let depth: Int
        let profile: String
        let iccBytes: Int

        // ImageIO can report an sRGB profile name from Exif alone. Count the embedded profile
        // in the primary JPEG's APP2 segments or classic TIFF's first directory, not the thumbnail.
        nonisolated private static func embeddedBytes(_ url: URL, jpeg: Bool) throws -> Int {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            return try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
                if jpeg {
                    let picture = try HDRUltraHDR.image(bytes, at: 0, end: bytes.count)
                    let prefix = Array("ICC_PROFILE\0".utf8)
                    return picture.segments.filter {
                        $0.marker == 0xe2 && $0.count > 18 && HDRUltraHDR.starts(bytes, $0.at + 4, with: prefix)
                    }.reduce(0) { $0 + $1.count - 18 }
                }
                guard bytes.count >= 8 else { throw CocoaError(.fileReadCorruptFile) }
                let little = bytes[0] == 0x49
                func number(_ offset: Int, _ length: Int) -> Int {
                    var value = 0
                    for i in 0..<length {
                        value = (value << 8) | Int(bytes[offset + (little ? length - 1 - i : i)])
                    }
                    return value
                }
                let directory = number(4, 4)
                guard number(2, 2) == 42, directory + 2 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
                let count = number(directory, 2)
                guard directory + 2 + count * 12 <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
                for i in 0..<count {
                    let entry = directory + 2 + 12 * i
                    if number(entry, 2) == 34675 {
                        let length = number(entry + 4, 4)
                        guard number(entry + 8, 4) + length <= bytes.count else { throw CocoaError(.fileReadCorruptFile) }
                        return length
                    }
                }
                return 0
            }
        }

        nonisolated static func read(_ url: URL, format: ExportRecipe.Format, expected: PixelSize) throws -> Self {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetType(source) as String? == (format == .jpeg ? "public.jpeg" : "public.tiff"),
                  let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = tags[kCGImagePropertyPixelWidth] as? Int, let h = tags[kCGImagePropertyPixelHeight] as? Int,
                  let depth = tags[kCGImagePropertyDepth] as? Int,
                  let profile = tags[kCGImagePropertyProfileName] as? String, !profile.isEmpty,
                  w == expected.width, h == expected.height, depth == format.bitDepth else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Self(size: PixelSize(width: w, height: h), depth: depth, profile: profile,
                        iccBytes: try embeddedBytes(url, jpeg: format == .jpeg))
        }
    }

    /// Hold the user-selected root's permission across placement and readback.
    nonisolated private static func deliverFile(_ file: URL, named name: String, in root: URL,
                                               format: ExportRecipe.Format?, size: PixelSize) throws -> (URL, FileDetails?) {
        guard let format else { return (try place(file, named: name, in: root), nil) }
        let scope = root.startAccessingSecurityScopedResource()
        defer { if scope { root.stopAccessingSecurityScopedResource() } }
        let directory = root.appending(path: format.rawValue, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var details: FileDetails?
        let url = try place(file, named: name, in: directory) { staged in
            details = try FileDetails.read(staged, format: format, expected: size)
        }
        return (url, details)
    }

    // MARK: the folder

    /// `file` into `folder` as `name`, or "-2", "-3" where the folder has the name already: copied in under
    /// a hidden name first and renamed only when whole, so no file in the folder is ever half written or
    /// written over.
    nonisolated static func place(_ file: URL, named name: String, in folder: URL,
                                  verify: (URL) throws -> Void = { _ in }) throws -> URL {
        let fm = FileManager.default
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let part = folder.appendingPathComponent(".\(UUID().uuidString).spkpart")
        try fm.copyItem(at: file, to: part)
        defer { try? fm.removeItem(at: part) }
        try verify(part)
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for n in 1...9_999 {
            let candidate = n == 1 ? name : "\(stem)-\(n)" + (ext.isEmpty ? "" : "." + ext)
            let target = folder.appendingPathComponent(candidate)
            if renamex_np(part.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            switch errno {
            case EEXIST: continue
            case ENOTSUP, EINVAL:
                // A disk that cannot rename exclusively (some network and FAT volumes): looked at first.
                if fm.fileExists(atPath: target.path) { continue }
                try fm.moveItem(at: part, to: target)
                return target
            default:
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// The folder Save to Files puts a Mac batch in: chosen once (Finder's open panel), kept for the next.
enum MacExportFolder {
    private static let key = "mac.export.folder"

    static func saved(in defaults: UserDefaults = .standard) -> URL? {
        guard let data = defaults.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func remember(_ url: URL, in defaults: UserDefaults = .standard) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let data = try? url.bookmarkData() { defaults.set(data, forKey: key) }
    }

    /// "hanze › Pictures › Export", as Finder's sidebar names the place.
    @MainActor static func place(_ url: URL) -> String {
        FolderReach.place(of: url, device: FolderReach.thisDevice).location.joined(separator: " › ")
    }
}
