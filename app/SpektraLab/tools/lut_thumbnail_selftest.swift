// No Metal device, UI, library or preference domain. Exercise the same request
// construction and serial, bounded queue used by the live LUT picker.
import Foundation

@main enum LUTThumbnailTests {
    @MainActor static func main() async {
        var checks = 0
        func check(_ ok: Bool, _ line: String) {
            guard ok else { print("FAIL: " + line); exit(1) }
            checks += 1
        }
        var hover = LUTAuditionDwell()
        let left = UUID(), right = UUID(), box = CGSize(width: 100, height: 70)
        check(!LUTAuditionDwell.accepts(CGPoint(x: 80, y: 12), in: box), "star area cannot audition")
        check(!LUTAuditionDwell.accepts(CGPoint(x: -1, y: 45), in: box), "outside the tile")
        check(LUTAuditionDwell.accepts(CGPoint(x: 12, y: 40), in: box), "inside the picture")
        let firstVisit = hover.enter(left, now: 1)!
        check(!hover.ready(firstVisit, now: 1.349), "short hover never acts")
        check(hover.ready(firstVisit, now: 1.36), "deliberate hover")
        let secondVisit = hover.enter(right, now: 1.5)!
        check(!hover.ready(firstVisit, now: 2), "a delayed request cannot take over the next tile")
        check(!hover.leave(left) && hover.ready(secondVisit, now: 2), "a late exit leaves another tile alone")
        check(hover.leave(right) && !hover.ready(secondVisit, now: 3), "leaving restores the photo immediately")
        let prior = hover.enter(right, now: 4)!
        hover.interrupt(now: 4.2)
        check(!hover.ready(prior, now: 7) && hover.enter(right, now: 4.3) == nil, "scroll or key invalidates, then suppresses entry")
        let next = hover.enter(right, now: 5)!
        check(next != prior && hover.ready(next, now: 6), "re-entry has its own identity")
        var pointer = LUTAuditionDwell()
        pointer.interrupt(now: 7)
        check(pointer.enter(left, now: 7.1, pointer: true) == nil &&
              pointer.enter(left, now: 8, pointer: true) == nil, "scrolling under a still pointer never arms a tile")
        pointer.moved()
        let fast = pointer.enter(left, now: 8.1, pointer: true)!
        pointer.moved()
        check(pointer.enter(left, now: 8.3, pointer: true) == nil &&
              pointer.ready(fast, now: 8.46), "motion in one photo preserves its dwell")
        pointer.interrupt(now: 9)
        pointer.moved()
        let retry = pointer.enter(left, now: 9.04, pointer: true)
        check(retry != nil && pointer.ready(retry!, now: 9.4), "deliberate motion after scrolling re-arms in the same photo")
        pointer.interrupt(now: 9.41)
        check(pointer.enter(right, now: 10, pointer: true) == nil, "a subsequent scroll discards the last motion")
        let frame = UUID(), revision = UUID()
        var asset = LUTAsset(id: "candidate", name: "B", size: 33, encoding: .srgb)
        var input = Adjustments()
        input.exposure = 1.3
        input.lut = LUTReference(id: "chosen", name: "A", intensity: 37)
        func key(_ id: UUID = frame, _ stamp: UUID = revision, hdr: Bool = false, crop: Geometry = .default) -> LUTThumbnailKey {
            LUTThumbnailKey(frame: id, revision: stamp, asset: asset, input: input, hdr: hdr, crop: crop)
        }
        let first = key()
        let preview = first.candidate(input)
        check(preview.lut?.id == asset.id && preview.lut?.intensity == 37, "candidate replaces, never compounds, the active look")
        check(input.lut?.id == "chosen" && preview.exposure == input.exposure, "source untouched, exposure carried")
        check(key(UUID()) != first && key(frame, UUID()) != first, "frame or rendered content invalidates")
        check(key(hdr: true) != first, "HDR change invalidates SDR rendition")
        var cut = Geometry.default
        cut.quarterTurns = 1
        check(key(crop: cut) != first, "a turn changes the displayed crop")
        asset.name = "renamed"
        check(key() == first, "renaming an asset does not change its pixels")
        asset.encoding = .displayP3
        check(key() != first, "redeclaring the encoding changes the rendered thumbnail")
        asset.encoding = .srgb
        input.lut?.intensity = 50
        check(key() != first && key().candidate(input).lut?.intensity == 50, "current strength")
        input.lut?.on = false
        check(key().candidate(input).lut?.intensity == 100 && input.lut?.on == false, "bypass previews at full strength without changing the switch")
        input.lut?.on = true
        input.lut?.intensity = 0
        check(key().candidate(input).lut?.intensity == 100, "zero strength still permits comparison")
        input.enabled = false
        let bypass = key().candidate(input)
        check(bypass.enabled && bypass.exposure == 0 && bypass.lut?.intensity == 100, "globally disabled edits stay out of the preview")
        input.enabled = true
        input.lut = nil
        check(key().candidate(input).lut?.intensity == 100, "first choice")
        let queue = LUTThumbnailQueue<Int>(limit: 2, bytes: 9)
        let one = key()
        let two = key(UUID())
        let three = key(UUID())
        func read(_ key: LUTThumbnailKey, _ value: Int, _ cost: Int = 4) async -> Int? {
            await queue.read(key) { _ in (value, cost) }
        }
        check(await read(one, 1) == 1, "initial render")
        check(await read(two, 2) == 2, "second render")
        check(await read(one, 9) == 1, "same request hits cache and updates recency")
        check(await read(three, 3) == 3, "third render")
        check(await read(two, 22) == 22, "oldest evicted")
        check(await read(one, 11, 8) == 11, "byte budget")
        check(await read(two, 222) == 222, "evict for large item")
        let failed = key(UUID())
        check(await queue.read(failed) { _ in nil } == nil, "failed render is a placeholder")
        check(await read(failed, 7) == 7, "failed render does not poison retry")
        let cancelled = key(UUID())
        let task = Task { @MainActor in await queue.read(cancelled) { _ in (81, 1) } }
        task.cancel()
        _ = await task.value
        check(await read(cancelled, 82) == 82, "pre-cancelled render cannot populate cache")
        let grid = (0..<721).map { _ in key(UUID()) }
        let before = grid[50]
        await withTaskGroup(of: Int?.self) { group in
            for value in 0..<24 {
                group.addTask { await queue.read(before) { _ in (value, 1) } }
            }
            var outputs = Set<Int>()
            for await value in group { if let value { outputs.insert(value) } }
            check(outputs.count == 1, "concurrent requests for one key render only once")
        }
        let started = AsyncStream.makeStream(of: Bool.self)
        let release = DispatchSemaphore(value: 0)
        let old = Task {
            await queue.read(grid[139]) { _ in
                started.continuation.yield(true)
                release.wait()
                return (1, 1)
            }
        }
        for await _ in started.stream { break }
        old.cancel()
        release.signal()
        check(await old.value == nil, "late result is discarded")
        check(await read(grid[139], 2) == 2, "late result cannot pollute the cache")
        queue.clear()
        check(await read(cancelled, 83) == 83, "memory pressure evicts")
        print("LUT thumbnail: \(checks) passed, 0 skipped")
    }
}
