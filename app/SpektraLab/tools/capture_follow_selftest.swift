import Foundation

@main
struct CaptureFollowTest {
    static func main() throws {
        // A complete thumbnail cannot vouch for sensor strips or tiled data.
        for (offset, length): (UInt8, UInt8) in [(17, 23), (68, 69)] {
            var plane = Data([73, 73, 42, 0, 8, 0, 0, 0, 2, 0,
                              offset, 1, 4, 0, 1, 0, 0, 0, 38, 0, 0, 0,
                              length, 1, 4, 0, 1, 0, 0, 0, 2, 0, 0, 0,
                              0, 0, 0, 0, 1])
            guard let partial = LensProfileReader.TIFF(data: plane),
                  !CaptureFeed.completePlanes(partial) else { fatalError("partial plane") }
            plane.append(2)
            guard let full = LensProfileReader.TIFF(data: plane),
                  CaptureFeed.completePlanes(full) else { fatalError("complete plane") }
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: "SampleSources/overscan/plain_bund.jpg"))
        let old = folder.appendingPathComponent("old.jpg")
        try bytes.write(to: old)
        var feed = CaptureFeed()
        func expect(_ name: String? = nil, line: Int = #line) throws {
            let result = try feed.poll(folder)?.lastPathComponent
            guard result == name else { print("line \(line): expected \(String(describing: name)), got \(String(describing: result))"); exit(1) }
        }
        try expect()
        try expect()
        try fm.createSymbolicLink(at: folder.appendingPathComponent("link.jpg"), withDestinationURL: old)
        try bytes.write(to: folder.appendingPathComponent(".temp.jpg"))
        try Data().write(to: folder.appendingPathComponent("empty.jpg"))
        for i in 1...10 {
            let name = "capture-\(11 - i).JPG"
            let file = folder.appendingPathComponent(name)
            try bytes.prefix(bytes.count / 2).write(to: file)
            try expect()
            try expect()
            try expect()
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes.dropFirst(bytes.count / 2))
            try handle.close()
            try expect()
            try expect(name)
            try expect()
        }
        let a = folder.appendingPathComponent("a.jpg")
        try bytes.write(to: a)
        try expect()
        try fm.removeItem(at: a)
        try expect()
        try bytes.write(to: a)
        try bytes.write(to: folder.appendingPathComponent("b.jpg"))
        try fm.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: a.path)
        try expect()
        try expect("b.jpg")
        try expect()
        let slow = folder.appendingPathComponent("slow.jpg")
        try bytes.prefix(70_000).write(to: slow)
        try expect()
        try expect()
        try bytes.write(to: folder.appendingPathComponent("newest.jpg"))
        try expect()
        try expect("newest.jpg")
        guard feed.incomplete.map(\.lastPathComponent).contains(slow.lastPathComponent) else { fatalError("unfinished row not hidden") }
        for _ in 0..<6 { try expect() }
        guard !feed.incomplete.map(\.lastPathComponent).contains(slow.lastPathComponent) else { fatalError("decoder failure hid a stable row indefinitely") }
        guard !CaptureFeed.hasJPEGEnd(Data([255,216,255,225,0,4,255,217,255,218,0,2,1])) else {
            fatalError("thumbnail EOI accepted as primary")
        }
        try bytes.write(to: slow)
        try expect()
        try expect()
        guard feed.needsSync, !feed.incomplete.map(\.lastPathComponent).contains(slow.lastPathComponent) else { fatalError("late arrival not synced") }
        // Some camera software appends application data after EOI.
        try (bytes + Data("appended metadata".utf8)).write(to: folder.appendingPathComponent("trailing.jpg"))
        try expect()
        try expect("trailing.jpg")
        print("capture follow: 10 split writes, initial contents, hidden files, links, removal and burst passed")
    }
}
