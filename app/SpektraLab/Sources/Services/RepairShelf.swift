//  RepairShelf.swift — where a photograph's repair layers (修复) are kept in the library: a record of their own beside
//  `library.json`, as the mask layers' (`LayerShelf`) and the watermarks' (`WatermarkShelf`) are, for the same reason.
//
//  **Why not `library.json`.** Every edit of the library is this app's own JSON (MAC-LIBRARY-DATA §3), and a 2.4.2
//  build re-encodes every edit through its typed coder at its next write: its `FrameEdit.init(from:)` reads the keys of
//  its `CodingKeys` and its `encode(to:)` writes those only, so a `repairs` key in `library.json` would be read past
//  and gone after 2.4.2's first change to the library — the person's repairs lost on the return to this build. A 2.4.2
//  build never opens `repairs.json`, so its repairs are there when this build reads the library again
//  (`tools/repair_model_selftest.swift` holds the split with 2.4.2's own key list).
//
//  So **`repairs.json`, beside `library.json`, one entry a frame by its id** — LayerShelf's rules, each the same:
//
//  - each frame's entry is read by itself (`ShelfItem`): one this build cannot read (a later build's, a layer of a
//    later version: `RepairLayer.currentVersion`) is kept as the JSON it was and written back as it was; the frame
//    opens without repairs;
//  - a file that does not read at all is set aside (`repairs.unreadable-<date>.json`) and not written over for the
//    rest of the launch unless a repair layer is made;
//  - a library whose frames have no repair layer and no `repairs.json` makes none;
//  - an entry whose frame is not in the library is dropped at the next write; an unread entry is kept while its frame
//    is there;
//  - written first, before `library.json` (`LibraryPersistence.write`), with the layers' and the marks' records.
//
//  `FrameEdit.repairs` keeps its one key and shape everywhere else an edit is written whole (a preset, the clipboard,
//  the edit history): only the library's own file is split.
//
//  Pure Foundation and generic over the frame, so `tools/repair_model_selftest.swift` holds the split and the join.

import Foundation

enum RepairShelf {
    static let fileName = "repairs.json"

    static func url(beside library: URL) -> URL {
        library.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    /// The record as written: each frame's repair layers by its id's string.
    struct Record: Codable {
        enum CodingKeys: String, CodingKey { case version = "version", frames = "frames" }
        var version = 1
        var frames: [String: ShelfItem<[RepairLayer]>] = [:]
    }

    /// `repairs.json` as read: the layers this build reads, by frame; the ones it does not, kept to be written back;
    /// and whether the file was there but did not read at all.
    struct Read {
        var repairs: [UUID: [RepairLayer]] = [:]
        var unread: [UUID: ShelfJSON] = [:]
        var unreadable = false
        var fileExisted = false
    }

    /// `repairs.json`'s bytes (nil: no file), entry by entry.
    static func read(_ data: Data?) -> Read {
        guard let data else { return Read() }
        guard let record = try? JSONDecoder().decode(Record.self, from: data) else { return Read(unreadable: true, fileExisted: true) }
        var out = Read(fileExisted: true)
        for (key, item) in record.frames {
            guard let id = UUID(uuidString: key) else { continue }
            switch item {
            case .read(let layers): if !layers.isEmpty { out.repairs[id] = layers }
            case .unread(let json): out.unread[id] = json
            }
        }
        return out
    }

    /// The frames' edits with the record's repairs put in, by id: the record's entry wins over an edit's own.
    static func joined<T>(_ frames: [T], _ read: Read, id: (T) -> UUID, edit: WritableKeyPath<T, FrameEdit>) -> [T] {
        frames.map { frame in
            guard let layers = read.repairs[id(frame)] else { return frame }
            var f = frame
            f[keyPath: edit].repairs = layers
            return f
        }
    }

    /// What is written: the frames with their edits' repairs taken out (for `library.json` and its shelves), and the
    /// record (the repairs this build holds, then the unread entries of frames still in the library).
    static func split<T>(_ frames: [T], unread: [UUID: ShelfJSON], id: (T) -> UUID,
                         edit: WritableKeyPath<T, FrameEdit>) -> (frames: [T], record: Record, made: Int) {
        var record = Record()
        var out: [T] = []
        out.reserveCapacity(frames.count)
        var present = Set<UUID>()
        for frame in frames {
            present.insert(id(frame))
            let layers = frame[keyPath: edit].repairs
            guard !layers.isEmpty else { out.append(frame); continue }
            record.frames[id(frame).uuidString] = .read(layers)
            var f = frame
            f[keyPath: edit].repairs = []
            out.append(f)
        }
        let made = record.frames.count
        for (frameID, json) in unread where present.contains(frameID) && record.frames[frameID.uuidString] == nil {
            record.frames[frameID.uuidString] = .unread(json)
        }
        return (out, record, made)
    }

    /// Whether a write of the library writes `repairs.json` (`LayerShelf.writes`, the same rule).
    static func writes(entries: Int, made: Int, fileExists: Bool, unreadable: Bool) -> Bool {
        LayerShelf.writes(entries: entries, made: made, fileExists: fileExists, unreadable: unreadable)
    }

    static func encode(_ record: Record) -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try? e.encode(record)
    }

    /// The copy of a `repairs.json` that did not read, beside it: `repairs.unreadable-<date>.json`.
    @discardableResult
    static func setAside(_ url: URL, at date: Date = Date(), files: FileManager = .default) -> URL? {
        LibraryShelf.setAside(url, at: date, files: files)
    }
}
