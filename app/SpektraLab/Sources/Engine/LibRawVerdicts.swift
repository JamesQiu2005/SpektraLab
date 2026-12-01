//  LibRawVerdicts.swift — which files LibRaw cannot read, remembered (2.5.0): such a file is decoded by Apple's decoder
//  under Apple's keys while LibRaw is chosen, and everything that names a decoder says Apple for it.
//
//  Tonight's first fix (260d459e, docs/rfc/2026-11-22-libraw-export-preview.md) stopped Apple's decode being kept, shown
//  and exported under LibRaw's keys, by making every LibRaw failure a failed develop. For a file LibRaw *refuses* (it ran
//  and said it cannot read this format: an iPhone's ProRAW DNG, RAW_decode_tests' IMG_9826.DNG) that is a person told to
//  switch the whole app's decoder for one file. The honest middle: the refusal is remembered here, by the file, and from
//  then on the file's decoder is Apple's (`RawDecoderChoice.forFile`) — its request, its keys, its stamp, its proxy, its
//  memos and its export all say Apple, so a switch of Settings to Apple finds those same pixels already made.
//
//  - **Only a refusal.** A helper that is missing, could not start, crashed or answered nothing usable
//    (`LibRawFailure.missing`, `.helper`) is a broken installation: never remembered, still a visible failure with Try
//    Again, never a silent fallback. Only `.refused` is a verdict on the file.
//  - **By the file as it is**: its whole path, its size and its modification time. A file moved, renamed, replaced or
//    edited is another key, and LibRaw is asked again; so is any file after LibRaw itself changes (the helper's version is
//    the file's, `libraw`): a later LibRaw may read it.
//  - **Kept**, beside the lens verdicts (`LensProfiles/libraw-verdicts.json`, versioned, written whole and atomically), so
//    a relaunch does not ask LibRaw again for every refused file and its keys do not flip to LibRaw's and back. A file a
//    later build wrote, or one that does not read, is set aside beside itself (`<name>.unreadable-<seconds>.json`, as
//    `KeptFileAside` does for the library's own files) and never written over.
//  - A file LibRaw reads is remembered too (`reads`): it is what tells a request that it needs no Apple twin
//    (`EngineHost.Request.ifRefused`).

import Foundation

enum LibRawVerdicts {
    struct Verdict: Codable, Equatable, Sendable {
        enum CodingKeys: String, CodingKey { case refused = "refused", why = "why", at = "at" }
        /// LibRaw refused the file (true), or decoded it (false).
        var refused: Bool
        /// LibRaw's own words for a refusal ("unsupported file format"), for the log.
        var why: String?
        var at: Date
    }

    private struct Store: Codable {
        enum CodingKeys: String, CodingKey { case version = "version", libraw = "libraw", files = "files" }
        var version = 1
        var libraw: String
        var files: [String: Verdict]
    }

    /// The helper's LibRaw, which every verdict is of; nil (no helper) keeps none.
    /// Set at launch to the helper's (`LibRawDecode.version`); nil keeps none (a self-test sets its own).
    nonisolated(unsafe) static var libraw: () -> String? = { nil }
    private static let store = Locked<(file: URL?, files: [String: Verdict], loaded: Bool)>((nil, [:], false))

    /// The file's identity as a key: its path, its size and its modification time (to the millisecond); nil where it
    /// cannot be read now (away, gone), which has no verdict.
    static func key(_ url: URL) -> String? {
        var st = stat()
        let path = url.standardizedFileURL.path
        guard stat(path, &st) == 0 else { return nil }
        let ms = Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec) / 1_000_000
        return path + "|" + String(st.st_size) + "|" + String(ms)
    }

    /// Reads the kept verdicts from `file` (nil: none kept, nothing written). Verdicts of another LibRaw are dropped.
    static func load(from file: URL?) {
        var files: [String: Verdict] = [:]
        if let file, let data = try? Data(contentsOf: file) {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            if let s = try? dec.decode(Store.self, from: data), s.version <= 1 {
                if s.libraw == libraw() { files = s.files }
            } else {
                setAside(file)
            }
        }
        // Merged under what this launch already learned (it is read off the main actor, and a decode may come first); what
        // was learned first is written now, which `record` held back so as not to write over the file unread.
        let (all, learned) = store.withLock { s -> ([String: Verdict], Bool) in
            let learned = s.files.contains { files[$0.key] != $0.value }
            s = (file, files.merging(s.files) { _, now in now }, true)
            return (s.files, learned)
        }
        if learned, let file { persist(all, to: file) }
    }

    /// The verdict on `url` as it is now. A file that cannot be read now (its disk away) keeps the last verdict kept for
    /// its path, so its keys do not move while it is away (a develop's stamp, "Preview out of date").
    static func verdict(_ url: URL) -> Verdict? {
        if let k = key(url) { return store.withLock { $0.files[k] } }
        let prefix = url.standardizedFileURL.path + "|"
        return store.withLock { s in s.files.filter { $0.key.hasPrefix(prefix) }.max { $0.value.at < $1.value.at }?.value }
    }

    /// LibRaw refused this file as it is now.
    static func refuses(_ url: URL) -> Bool { verdict(url)?.refused == true }

    /// LibRaw has been asked about this file as it is now (read or refused).
    static func known(_ url: URL) -> Bool { verdict(url) != nil }

    /// What LibRaw did with the file: kept, and written where there is a file. A verdict already kept is not written again.
    static func record(_ url: URL, refused: Bool, why: String? = nil) {
        guard libraw() != nil, let k = key(url) else { return }
        let (file, all, changed) = store.withLock { s -> (URL?, [String: Verdict], Bool) in
            if s.files[k]?.refused == refused { return (s.file, s.files, false) }
            s.files[k] = Verdict(refused: refused, why: why, at: Date())
            // Not written before the kept file is read (`load` writes it then): it would be written over unread.
            return (s.file, s.files, s.loaded)
        }
        guard changed, let file else { return }
        persist(all, to: file)
    }

    /// A kept file that does not read, copied beside itself before anything is written over it.
    private static func setAside(_ file: URL) {
        let name = file.deletingPathExtension().lastPathComponent + ".unreadable-\(Int(Date().timeIntervalSince1970)).json"
        try? FileManager.default.copyItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent(name))
    }

    private static func persist(_ all: [String: Verdict], to file: URL) {
        guard let version = libraw() else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(Store(libraw: version, files: all)) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// Every verdict forgotten, as at a launch before the kept file is read (`load` again after it).
    static func forgetAll() {
        store.withLock { $0.files.removeAll(); $0.loaded = false }
    }
}
