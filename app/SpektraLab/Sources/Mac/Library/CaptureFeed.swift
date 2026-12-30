// One feed per follow session. Poll off the main actor, only inspecting files
// that arrived after the photographer turned following on.
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CaptureFeed: Sendable {
    private struct Stamp: Equatable {
        let size: Int
        let modified: Date
        let created: Date?
    }

    // A slow transfer can finish after a later shot. Sync both, but never
    // move the viewer back to the earlier arrival.
    private var arrivals: [URL: Int] = [:]
    private var sequence = 0
    private var shown = 0
    private(set) var needsSync = false
    // A decoder refusal is not proof of a transfer in progress. Show such
    // a file in the grid, retry it, and never switch the viewer until valid.
    var incomplete: Set<URL> {
        Set(pending.keys.filter { failed[$0] == nil || failed[$0]!.until > tick })
    }

    private var known: Set<URL>?
    private var pending: [URL: Stamp] = [:]
    private var failed: [URL: (until: Int, retry: Int)] = [:]
    private var tick = 0

    mutating func poll(_ folder: URL) throws -> URL? {
        tick += 1
        needsSync = false
        let files = Set(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [],
                                                                   options: .skipsHiddenFiles))
        guard let baseline = known else { known = files; return nil }
        known = baseline.intersection(files)
        pending = pending.filter { files.contains($0.key) }
        failed = failed.filter { files.contains($0.key) }
        arrivals = arrivals.filter { files.contains($0.key) }
        var fresh: [(URL, Date)] = []
        var ready: [URL] = []
        for url in files.subtracting(baseline) {
            try Task.checkCancellation()
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
                  let stamp = Self.stamp(url) else { continue }
            if arrivals[url] == nil { fresh.append((url, stamp.modified)) }
            guard pending.updateValue(stamp, forKey: url) == stamp else {
                failed.removeValue(forKey: url)
                continue
            }
            guard stamp.size > 0, tick >= (failed[url]?.retry ?? 0) else { continue }
            guard Self.readable(url), Self.stamp(url) == stamp else {
                if failed[url] == nil { needsSync = true }
                failed[url] = (failed[url]?.until ?? tick + 5, tick + 5)
                continue
            }
            known?.insert(url)
            pending.removeValue(forKey: url)
            failed.removeValue(forKey: url)
            ready.append(url)
        }
        // Only break ties within a poll by modification time and path.
        for (url, _) in fresh.sorted(by: { ($0.1, $0.0.path) < ($1.1, $1.0.path) }) {
            sequence += 1
            arrivals[url] = sequence
        }
        needsSync = needsSync || !ready.isEmpty
        var target: URL?
        for url in ready {
            if let order = arrivals.removeValue(forKey: url), order > shown {
                shown = order
                target = url
            }
        }
        return target
    }

    private static func stamp(_ url: URL) -> Stamp? {
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey
        ]), values.isRegularFile == true, values.isSymbolicLink == false,
        let size = values.fileSize, let modified = values.contentModificationDate else { return nil }
        return Stamp(size: size, modified: modified, created: values.creationDate)
    }

    // Embedded previews can be complete long before a RAW's sensor data.
    // Require every advertised TIFF strip or tile to be present.
    static func completePlanes(_ tiff: LensProfileReader.TIFF) -> Bool {
        func value(_ entry: LensProfileReader.Entry, _ index: Int) -> Int? {
            guard entry.type == 3 || entry.type == 4 else { return nil }
            let width = entry.type == 3 ? 2 : 4
            let at = entry.offset + index * width
            guard at + width <= tiff.data.count else { return nil }
            return width == 2 ? Int(tiff.u16(at)) : Int(tiff.u32(at))
        }
        var found = false
        for directory in tiff.ifds {
            for (start, length) in [(273, 279), (324, 325)] {
                guard let offsets = directory.entries[start] else { continue }
                guard let sizes = directory.entries[length], sizes.count == offsets.count,
                      sizes.count > 0, sizes.count <= tiff.data.count / 2 else { return false }
                for i in 0..<sizes.count {
                    guard let pos = value(offsets, i), let count = value(sizes, i),
                          pos > 0, count > 0, pos + count <= tiff.data.count else { return false }
                }
                found = true
            }
        }
        return found
    }

    // Skip APP segments (which may contain their own thumbnail EOI).
    // The primary EOI can be followed by metadata or another image.
    static func hasJPEGEnd(_ data: Data) -> Bool {
        guard data.count >= 4, data[0] == 0xff, data[1] == 0xd8 else { return false }
        var i = 2
        while i + 1 < data.count {
            guard data[i] == 0xff else { return false }
            i += 1
            if data[i] == 0xff { continue }
            let marker = data[i]
            i += 1
            guard i + 1 < data.count else { return false }
            let size = Int(data[i]) * 256 + Int(data[i + 1])
            guard size >= 2, i + size <= data.count else { return false }
            i += size
            if marker == 0xda { return data.range(of: Data([0xff, 0xd9]), in: i..<data.count) != nil }
        }
        return false
    }

    private static func readable(_ url: URL) -> Bool {
        // ImageIO can show a truncated JPEG during a pause in the transfer.
        if ["jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), hasJPEGEnd(data) else { return false }
        }
        if let tiff = LensProfileReader.tiff(url), !completePlanes(tiff) { return false }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete else { return false }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 256,
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil
            && CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }
}

actor CaptureMonitor {
    private var feed = CaptureFeed()
    func next(in folder: URL) throws -> (target: URL?, sync: Bool, incomplete: Set<String>) {
        let target = try feed.poll(folder)
        return (target, feed.needsSync, Set(feed.incomplete.map { ($0.path as NSString).standardizingPath.precomposedStringWithCanonicalMapping }))
    }
}
