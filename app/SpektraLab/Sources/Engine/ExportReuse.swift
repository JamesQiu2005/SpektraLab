//  ExportReuse.swift — two short-lived, independent opportunities inside an
//  already-admitted full export. Neither touches the page's editing session.

#if SPK_ENGINE
import Foundation
import Metal

final class ExportReuse: @unchecked Sendable {
    /// Only the ordinary Files path opts in. Preserve the exact submitted
    /// plan, frame revision, applied wire and output order, including metadata.
    struct Snapshot: Equatable, Sendable {
        let plan: ExportPlan
        let recipe: ExportRecipe
        let variant: String?
        var edit: FrameEdit

        init(_ frame: LibraryFrame, _ plan: ExportPlan, _ recipe: ExportRecipe) {
            self.plan = plan
            self.recipe = recipe
            variant = frame.variant
            edit = frame.edit
            // Results of reading this same file, never inputs. The decoder's
            // source, treatment and the As Shot modes themselves stay keyed.
            edit.rawExposureFacts = nil
            if edit.decode.temperatureAsShot { edit.decode.temperature = 0 }
            if edit.decode.tintAsShot { edit.decode.tint = 0 }
        }
    }

    private struct Input: Equatable {
        let frame: UUID
        let variant: String?
        let source: ExportRevision
        let settings: DecodeSettings
        let lens: LensResolution?
        let cut: Geometry?
        let raw: Bool
    }

    private struct FileKey: Equatable {
        let input: Input
        let snapshot: Snapshot
        let wire: [String: ParamValue]
        let order: ExportOrder
    }

    private struct Entry {
        let key: FileKey
        let copy: ExportClone
        let size: PixelSize
        let expires: DispatchTime
    }

    /// Only the serial engine queue touches the current job. The expiry
    /// callback and trim may run concurrently. A trim also vetoes a late keep.
    private var pending: (job: UUID, generation: Int, input: Input, key: FileKey?)?
    private let lock = NSLock()
    private var generation = 0
    private var decode: (input: Input, frame: DecodedFrame)?
    private var files: [Entry] = []

    func end() { pending = nil }

    func trim(keepingFiles: Bool) {
        lock.withLock {
            generation &+= 1
            decode = nil
            if !keepingFiles { files.removeAll() }
        }
    }

    /// A file hit remains a real scheduler job. A miss continues through
    /// the usual kept-render, decode, render and write paths.
    func begin(_ job: RenderJob, _ r: EngineHost.Request) -> ExportWriter.Written? {
        pending = nil
        guard let snapshot = r.exportSnapshot, case .export(var order) = r.purpose,
              job.tier == .full, r.longEdge == nil, r.piece == nil, !r.laysSource,
              r.digital == nil, r.ifRefused == nil, r.decodesWith == .system, r.proxy == nil,
              order.metadataFrom == r.source, let source = ExportRevision(r.source) else { return nil }
        let input = Input(frame: r.frameID, variant: snapshot.variant, source: source, settings: snapshot.edit.decode,
                          lens: r.lens, cut: r.cut, raw: r.isRAW)
        pending = (job.id, lock.withLock { generation }, input, nil)

        // Never freeze a random draw or a missing external resource. Bypass
        // existing zoom renders too. They have their own ownership and stamp.
        guard r.wire["grain_active"] == .bool(false), r.wire["glare_active"] == .bool(false),
              !r.wearsFilm, r.watermarks.isEmpty, r.sceneLayers == nil, r.plate == nil,
              r.hdrCurve == nil, r.slideHDR == nil, !order.gainMap, order.slideHeadroom == nil,
              order.sheet == nil, order.layers == nil, order.adjustments?.lut == nil,
              order.jpegByteLimit == nil, order.format == .jpeg || order.format == .tiff,
              r.fullRender.map({ !FileManager.default.fileExists(atPath: $0.url.path) }) ?? true else { return nil }
        let url = order.url
        order.url = r.source  // only the new destination is immaterial
        let key = FileKey(input: input, snapshot: snapshot, wire: r.wire, order: order)
        pending?.key = key
        let entry = lock.withLock { () -> Entry? in
            let now = DispatchTime.now()
            files.removeAll { $0.expires <= now }
            return files.first { $0.key == key }
        }
        guard let entry else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds
        guard entry.copy.copy(to: url, from: source) else { return nil }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        return ExportWriter.Written(url: url, size: entry.size, bytes: entry.copy.bytes,
                                    seconds: elapsed, phases: ["clone": elapsed])
    }

    /// File data is APFS copy-on-write, never a hard link to the user's
    /// destination. Keep at most a minute of files within the process and
    /// volume budgets, with earlier eviction on pressure or a trim. The
    /// queue's five-second idle trim still releases every GPU buffer.
    func keep(_ job: RenderJob, written: ExportWriter.Written) {
        guard let pending, pending.job == job.id, let key = pending.key, written.hdr == nil,
              written.bytes <= 512 << 20, written.size == key.snapshot.plan.output, key.input.source.current,
              let copy = ExportClone(written.url, bytes: written.bytes) else { return }
        let expires = DispatchTime.now() + 60
        lock.withLock {
            guard generation == pending.generation else { return }
            files.removeAll { $0.key == key }
            files.append(Entry(key: key, copy: copy, size: written.size, expires: expires))
            var total = files.reduce(Int64(0)) { $0 + $1.copy.bytes }
            while !copy.budget.allows(count: files.count, size: total) {
                total -= files.removeFirst().copy.bytes
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: expires) { [weak self, weak copy] in
            guard let self, let copy else { return }
            self.lock.withLock { self.files.removeAll { $0.copy === copy } }
        }
    }

    /// Claim the one clean source before making it nonvolatile. A purged
    /// resource is discarded unconditionally. A different look may use the
    /// same input, but always renders and encodes the new edit normally.
    func takeDecode(_ job: RenderJob) -> DecodedFrame? {
        let kept = lock.withLock {
            defer { decode = nil }
            return decode
        }
        guard let kept, let pending, pending.job == job.id, pending.input == kept.input,
              kept.input.source.current, ExportHardware.canKeep(kept.frame.buffer),
              kept.frame.buffer.setPurgeableState(.nonVolatile) == .volatile else { return nil }
        var frame = kept.frame
        frame.how = "the original decode kept in purgeable memory"
        return frame
    }

    /// Only after spk_open_device has copied the pixels and flushed its
    /// command buffer. No strip, page, layer or other reader holds this decode.
    func opened(_ job: RenderJob, frame: DecodedFrame) {
        guard let pending, pending.job == job.id, pending.input.raw,
              pending.input.source.current, ExportHardware.canKeep(frame.buffer) else { return }
        lock.withLock {
            guard generation == pending.generation,
                  frame.buffer.setPurgeableState(.volatile) == .nonVolatile else { return }
            decode = (pending.input, frame)
        }
    }
}
#endif
