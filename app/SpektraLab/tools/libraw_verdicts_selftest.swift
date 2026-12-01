// libraw_verdicts_selftest.swift — which files LibRaw refused, remembered (Sources/Engine/LibRawVerdicts.swift, 2.5.0): by the
// file as it is (its path, size and modification time), kept across a relaunch, dropped when LibRaw changes, kept for a
// file whose disk is away, and a kept file that does not read is set aside, never written over.
//
// The app's own proof is `tools/export_preview_check.sh`'s R8 (`MacExportPreviewRawCheck.refused`).

import Foundation

/// The app's lock (`Engine/LensCorrection.swift`), as `LibRawVerdicts` uses it.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body(&value) }
}

@main enum LibRawVerdictsSelftest {
    static var count = 0
    static func hold(_ ok: Bool, _ what: String) {
        guard ok else { print("FAIL: \(what)"); exit(1) }
        count += 1
    }

    static func main() {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("libraw-verdicts-\(getpid())")
        try? fm.removeItem(at: dir)
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let store = dir.appendingPathComponent("libraw-verdicts.json")
        var version: String? = "0.23.0"
        LibRawVerdicts.libraw = { version }
        LibRawVerdicts.load(from: store)

        let a = dir.appendingPathComponent("IMG_9826.DNG"), b = dir.appendingPathComponent("P1.ORF")
        fm.createFile(atPath: a.path, contents: Data(repeating: 1, count: 100))
        fm.createFile(atPath: b.path, contents: Data(repeating: 2, count: 100))
        hold(!LibRawVerdicts.known(a) && !LibRawVerdicts.refuses(a), "a file LibRaw was never asked about has no verdict")
        LibRawVerdicts.record(a, refused: true, why: "Unsupported file format")
        LibRawVerdicts.record(b, refused: false)
        hold(LibRawVerdicts.refuses(a) && LibRawVerdicts.known(b) && !LibRawVerdicts.refuses(b), "a refusal and a read are kept apart")

        // Kept across a relaunch.
        LibRawVerdicts.forgetAll()
        hold(!LibRawVerdicts.known(a), "forgotten in memory")
        LibRawVerdicts.load(from: store)
        hold(LibRawVerdicts.refuses(a) && LibRawVerdicts.known(b), "read back from the kept file")

        // Edited: another size or another time is another file, asked again.
        let h = try! FileHandle(forWritingTo: a)
        h.seekToEndOfFile(); h.write(Data([9])); h.closeFile()
        hold(!LibRawVerdicts.known(a), "an edited file is asked again")
        LibRawVerdicts.record(a, refused: true, why: "again")
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: b.path)
        hold(!LibRawVerdicts.known(b), "a file touched since is asked again")

        // Moved: another path, asked again; and the old path, gone, keeps nothing a key can find.
        let moved = dir.appendingPathComponent("moved.DNG")
        try! fm.copyItem(at: a, to: moved)
        hold(!LibRawVerdicts.known(moved), "a file copied or moved elsewhere is asked again")

        // Away: a file that cannot be read now keeps the last verdict for its path.
        let aside = dir.appendingPathComponent("aside.DNG")
        try! fm.moveItem(at: a, to: aside)
        hold(LibRawVerdicts.refuses(a), "a file away (its disk ejected) keeps its last verdict, so its keys do not move")
        try! fm.moveItem(at: aside, to: a)

        // Another LibRaw: nothing kept is believed.
        version = "0.24.0"
        LibRawVerdicts.forgetAll()           // a launch with another LibRaw
        LibRawVerdicts.load(from: store)
        hold(!LibRawVerdicts.known(a), "a new LibRaw asks every file again")
        version = "0.23.0"
        LibRawVerdicts.forgetAll()
        LibRawVerdicts.load(from: store)
        hold(LibRawVerdicts.refuses(a), "the same LibRaw reads its verdicts back")
        // Learned before the kept file is read (it is read off the main actor): kept, not overwritten by the read.
        LibRawVerdicts.forgetAll()
        LibRawVerdicts.record(moved, refused: true)
        LibRawVerdicts.load(from: store)
        hold(LibRawVerdicts.refuses(moved) && LibRawVerdicts.refuses(a), "a verdict learned before the read is merged with the kept ones")

        // No helper: nothing recorded.
        version = nil
        LibRawVerdicts.record(b, refused: true)
        hold(!LibRawVerdicts.refuses(b), "with no LibRaw there is no verdict to keep")
        version = "0.23.0"

        // A kept file that does not read: set aside, not written over, nothing believed.
        try! Data("{ not json".utf8).write(to: store)
        LibRawVerdicts.forgetAll()
        LibRawVerdicts.load(from: store)
        let asides = (try? fm.contentsOfDirectory(atPath: dir.path))?.filter { $0.hasPrefix("libraw-verdicts.unreadable-") } ?? []
        hold(asides.count == 1 && !LibRawVerdicts.known(a), "an unreadable file is set aside (\(asides))")
        print("libraw_verdicts_selftest: \(count) checks passed")
    }
}
