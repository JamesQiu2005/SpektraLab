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
    var incomplete: Set<URL> { Set(pending.keys) }

    private var known: Set<URL>?
    private var pending: [URL: Stamp] = [:]
    private var rejected: [URL: Stamp] = [:]

    mutating func poll(_ folder: URL) throws -> URL? {
        needsSync = false
        let files = Set(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [],
                                                                   options: .skipsHiddenFiles))
        guard let baseline = known else { known = files; return nil }
        known = baseline.intersection(files)
        pending = pending.filter { files.contains($0.key) }
        rejected = rejected.filter { files.contains($0.key) }
        arrivals = arrivals.filter { files.contains($0.key) }
        var fresh: [(URL, Date)] = []
        var ready: [URL] = []
        for url in files.subtracting(baseline) {
            try Task.checkCancellation()
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
                  let stamp = Self.stamp(url) else { continue }
            if arrivals[url] == nil { fresh.append((url, stamp.modified)) }
            guard pending.updateValue(stamp, forKey: url) == stamp, stamp.size > 0,
                  rejected[url] != stamp else { continue }
            guard Self.readable(url), Self.stamp(url) == stamp else {
                rejected[url] = stamp
                continue
            }
            known?.insert(url)
            pending.removeValue(forKey: url)
            rejected.removeValue(forKey: url)
            ready.append(url)
        }
        // Only break ties within a poll by modification time and path.
        for (url, _) in fresh.sorted(by: { ($0.1, $0.0.path) < ($1.1, $1.0.path) }) {
            sequence += 1
            arrivals[url] = sequence
        }
        needsSync = !ready.isEmpty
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

    private static func readable(_ url: URL) -> Bool {
        // ImageIO can show a truncated JPEG during a pause in the transfer.
        if ["jpg", "jpeg"].contains(url.pathExtension.lowercased()) {
            guard let file = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? file.close() }
            guard let end = try? file.seekToEnd(), end >= 2,
                  (try? file.seek(toOffset: end - 2)) != nil,
                  (try? file.read(upToCount: 2)) == Data([0xff, 0xd9]) else { return false }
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
