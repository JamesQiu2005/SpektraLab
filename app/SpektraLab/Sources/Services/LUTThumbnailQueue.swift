// Pixel identity for one visible candidate. Names, search groups and favourites
// are deliberately absent. The page owns its input revision, so reopening the
// same frame cannot reuse another session's rendition.
import Foundation

struct LUTThumbnailKey: Equatable, Sendable {
    let frame: UUID
    let revision: UUID
    let change: UInt64
    let id: String
    let encoding: LUTEncoding
    let hdr: Bool
    let crop: Geometry
    let amount: Double
    let enabled: Bool
    let on: Bool

    init(frame: UUID, revision: UUID, change: UInt64 = 0, asset: LUTAsset,
         input: Adjustments, hdr: Bool, crop: Geometry) {
        self.frame = frame
        self.revision = revision
        self.change = change
        id = asset.id
        encoding = asset.encoding
        self.hdr = hdr
        self.crop = crop
        enabled = input.enabled
        on = input.lut?.on ?? true
        amount = input.lut?.intensity ?? 100
    }

    /// Browser-only SDR audition. Retain active edits and replace the last
    /// colour step. With editing bypassed, even the other controls are off.
    func candidate(_ input: Adjustments) -> Adjustments {
        var preview = enabled ? input : Adjustments()
        let intensity = enabled && on && amount > 0 ? amount : 100
        preview.lut = LUTReference(id: id, name: "", intensity: intensity)
        return preview
    }
}

/// One worker for all picker windows. Layer2Work.local may block on a mask
/// plane, so it must run on a dedicated queue, not a Swift executor. Lazy
/// cell tasks own the cancellation token; a scrolled-away job does no I/O.
final class LUTThumbnailQueue<Value: Sendable>: @unchecked Sendable {
    final class Ticket: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        var cancelled: Bool { lock.withLock { stopped } }
        fileprivate func cancel() { lock.withLock { stopped = true } }
    }

    private let queue = DispatchQueue(label: "com.spektralab.lut.thumbnails", qos: .utility)
    private let limit: Int
    private let bytes: Int
    private var used = 0
    private var entries: [(key: LUTThumbnailKey, value: Value, cost: Int)] = []

    init(limit: Int = 48, bytes: Int = 12 << 20) {
        self.limit = limit
        self.bytes = bytes
    }

    func clear(_ extra: @escaping @Sendable () -> Void = {}) {
        queue.async { [self] in
            entries.removeAll()
            used = 0
            extra()
        }
    }

    func read(_ key: LUTThumbnailKey, render: @escaping @Sendable (Ticket) -> (Value, Int)?) async -> Value? {
        let ticket = Ticket()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                queue.async { [self] in
                    guard !ticket.cancelled else { done.resume(returning: nil); return }
                    if let index = entries.firstIndex(where: { $0.key == key }) {
                        let hit = entries.remove(at: index)
                        entries.append(hit)
                        done.resume(returning: hit.value)
                        return
                    }
                    guard let (value, cost) = autoreleasepool(invoking: { render(ticket) }), !ticket.cancelled else {
                        done.resume(returning: nil)
                        return
                    }
                    if limit > 0, cost > 0, cost <= bytes {
                        while entries.count >= limit || used > bytes - cost { used -= entries.removeFirst().cost }
                        entries.append((key, value, cost))
                        used += cost
                    }
                    done.resume(returning: value)
                }
            }
        } onCancel: { ticket.cancel() }
    }
}

/// One pointer visit, including when it returns to the same tile. A late
/// exit from one tile cannot dismiss a preview started by another.
struct LUTAuditionDwell {
    private var current: (tile: UUID, visit: UUID, deadline: TimeInterval)?
    private var quietUntil: TimeInterval = 0

    static func accepts(_ point: CGPoint, in size: CGSize) -> Bool {
        CGRect(origin: .zero, size: size).contains(point) &&
            !(point.x >= size.width - 29 && point.y <= 29)
    }

    // SwiftUI can emit an active hover when scrolling a new tile under a
    // stationary pointer. Only an actual mouse move after the interruption
    // can start another visit. Its full dwell outlasts the quiet period.
    private var motion = false
    mutating func moved() { motion = true }

    mutating func enter(_ tile: UUID, now: TimeInterval, pointer: Bool = false) -> UUID? {
        if pointer {
            guard motion else { return nil }
            motion = false
            guard current?.tile != tile else { return nil }
        } else if now < quietUntil { return nil }
        let visit = UUID()
        current = (tile, visit, now + 0.35)
        return visit
    }

    func ready(_ visit: UUID, now: TimeInterval) -> Bool {
        guard let current, current.visit == visit else { return false }
        return now >= current.deadline
    }

    mutating func leave(_ tile: UUID) -> Bool {
        guard current?.tile == tile else { return false }
        current = nil
        return true
    }

    mutating func interrupt(now: TimeInterval) {
        current = nil
        motion = false
        quietUntil = now + 0.25
    }
}
