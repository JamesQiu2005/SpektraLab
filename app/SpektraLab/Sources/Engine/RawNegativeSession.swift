// RawNegativeSession.swift — one photographed negative, one editable draft.
// Keep the decoded image out of history. The record contains only source-bound
// settings, never an absolute path or a measurement borrowed from another scan.
import CoreImage
import Darwin
import Foundation

struct RawNegativeSession {
    enum Failure: Error { case wrongFrame, differentScan, newerRecord, invalidRotation }

    private struct State: Codable, Equatable {
        enum CodingKeys: String, CodingKey { case adjustment = "adjustment", turns = "turns" }
        var adjustment: RawNegative.Adjustment?
        var turns = 0
    }

    private struct Record: Codable {
        enum CodingKeys: String, CodingKey {
            case version = "version", frameID = "frameID", digest = "digest"
            case width = "width", height = "height", state = "state"
        }
        let version: Int
        let frameID: UUID
        let digest: Data
        let width, height: Int
        let state: State
    }

    let frameID: UUID
    private let source: RawNegative
    private let digest: Data
    private var state = State()
    private var history = EditHistory<State>()

    init(frameID: UUID, source: RawNegative, saved: Data? = nil) throws {
        self.frameID = frameID
        self.source = source
        digest = try source.sourceDigest()
        if let saved {
            let record = try JSONDecoder().decode(Record.self, from: saved)
            guard record.version == 1 else { throw Failure.newerRecord }
            guard record.frameID == frameID else { throw Failure.wrongFrame }
            guard record.digest == digest, record.width == source.width, record.height == source.height else {
                throw Failure.differentScan
            }
            guard (0...3).contains(record.state.turns) else { throw Failure.invalidRotation }
            if let edit = record.state.adjustment { try source.validate(edit) }
            state = record.state
        }
    }

    var adjustment: RawNegative.Adjustment? { state.adjustment }
    var sourceSize: CGSize { CGSize(width: source.width, height: source.height) }
    var quarterTurns: Int { state.turns }
    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }

    fileprivate static func owns(_ data: Data, id: UUID) -> Bool {
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else { return false }
        return record.version == 1 && record.frameID == id
    }

    func encoded() throws -> Data {
        try source.checkSource()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Record(version: 1, frameID: frameID, digest: digest, width: source.width,
                                         height: source.height, state: state))
    }

    private mutating func commit(_ next: State) {
        if history.record(from: state, to: next) { state = next }
    }

    /// Coordinates always refer to the oriented camera crop, before film rotation.
    /// Validate before recording so a failed pick leaves both undo and redo intact.
    mutating func select(_ box: RawNegative.Region) throws {
        var fresh = RawNegative.Adjustment(box: box)
        if let previous = state.adjustment {
            fresh.gamma = previous.gamma
            fresh.span = previous.span
            fresh.balanceEV = previous.balanceEV
        }
        try source.validate(fresh)
        commit(State(adjustment: fresh, turns: state.turns))
    }

    /// Commit once when a slider lifts. Intermediate previews do not add undo steps.
    mutating func adjust(gamma: Float, span: Float, balanceEV: RawNegative.RGB) throws {
        guard var edit = state.adjustment else { throw RawNegative.SampleError.missing }
        edit.gamma = gamma
        edit.span = span
        edit.balanceEV = balanceEV
        try source.validate(edit)
        commit(State(adjustment: edit, turns: state.turns))
    }

    func preview(gamma: Float, span: Float, balanceEV: RawNegative.RGB, step: Int) throws -> CIImage {
        guard var edit = state.adjustment else { throw RawNegative.SampleError.missing }
        edit.gamma = gamma
        edit.span = span
        edit.balanceEV = balanceEV
        return rotated(try source.positive(edit, step: step))
    }

    mutating func turn(clockwise: Bool) {
        commit(State(adjustment: state.adjustment, turns: (state.turns + (clockwise ? 1 : 3)) % 4))
    }

    mutating func undo() {
        if let prior = history.undo() { state = prior }
    }

    mutating func redo() {
        if let next = history.redo() { state = next }
    }

    /// Write the rotated positive at sensor-crop resolution, independent of the
    /// comparison view. The caller publishes or removes the staged file.
    func stagePositiveTIFF(in folder: URL) throws -> URL {
        guard adjustment != nil, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw RawNegative.SampleError.invalid
        }
        let frame = try image()
        let part = folder.appendingPathComponent(".\(UUID().uuidString).tif")
        do {
            let context = CIContext(options: [.workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
            try context.writeTIFFRepresentation(of: frame, to: part, format: .RGBA16, colorSpace: space)
            return part
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    func image(original: Bool = false, step: Int = 1) throws -> CIImage {
        let image: CIImage
        if !original, let edit = state.adjustment {
            image = try source.positive(edit, step: step)
        } else {
            image = try source.original(linearProPhoto: LibRawDecode.linearProPhoto)
            guard step > 0, step <= min(source.width, source.height) else { throw RawNegative.SampleError.invalid }
            if step > 1 {
                let w = (source.width + step - 1) / step, h = (source.height + step - 1) / step
                let scaled = image.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / CGFloat(source.width),
                                                                    y: CGFloat(h) / CGFloat(source.height)))
                return rotated(scaled.cropped(to: CGRect(x: 0, y: 0, width: w, height: h)))
            }
        }
        return rotated(image)
    }

    private func rotated(_ image: CIImage) -> CIImage {
        image.oriented(forExifOrientation: [1, 6, 3, 8][state.turns])
    }
}

/// One small record per library frame, separate from library.json so an older
/// library writer cannot discard it. The actor coordinates windows in this process.
actor RawNegativeDrafts {
    static let shared = RawNegativeDrafts()
    enum Failure: Error { case conflict, detached }

    func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    // A removal can run while save is awaiting the main-actor catalog check.
    private var removalGeneration = 0

    private struct Index: Decodable {
        struct Entry: Decodable { let id: UUID }
        let schemaVersion: Int
        let frames: [Entry]
    }

    /// Two app instances may read the same revision. Lock the containing
    /// directory because atomic replacement changes the draft's inode, and
    /// there is no draft to lock at first save. Never suspend under the lock.
    private func withDraftLock(in folder: URL, _ body: () throws -> Void) throws {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try body()
    }

    /// Flush is best-effort. Keep drafts if either on-disk catalog still names
    /// the frame or cannot be read. Never sweep unrelated or future records.
    func remove(_ ids: Set<UUID>, beside library: URL, variants: URL) {
        removalGeneration &+= 1
        guard let first = ids.first else { return }
        let folder = Self.url(beside: library, id: first).deletingLastPathComponent()
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType) == .typeDirectory else { return }
        var gone = ids
        do {
            for url in [library, variants] {
                guard let data = try read(url) else {
                    if url == library { return }
                    continue
                }
                let index = try JSONDecoder().decode(Index.self, from: data)
                guard index.schemaVersion == 1 else { return }
                gone.subtract(index.frames.map(\.id))
            }
        } catch { return }
        guard !gone.isEmpty else { return }
        try? withDraftLock(in: folder) {
            for id in gone {
                let file = Self.url(beside: library, id: id)
                guard (try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular,
                      let data = try? read(file), RawNegativeSession.owns(data, id: id) else { continue }
                try? fm.removeItem(at: file)
            }
        }
    }

    func save(_ session: RawNegativeSession, beside library: URL, replacing opened: Data?,
              isCurrent: @MainActor @Sendable () -> Bool) async throws {
        var generation: Int
        repeat {
            generation = removalGeneration
            guard await isCurrent() else { throw Failure.detached }
        } while generation != removalGeneration
        let url = Self.url(beside: library, id: session.frameID)
        let record = try session.encoded()
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try withDraftLock(in: folder) {
            guard try read(url) == opened else { throw Failure.conflict }
            try record.write(to: url, options: .atomic)
        }
    }

    nonisolated static func url(beside library: URL, id: UUID) -> URL {
        library.deletingLastPathComponent().appendingPathComponent("NegativeDrafts", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".json")
    }
}
