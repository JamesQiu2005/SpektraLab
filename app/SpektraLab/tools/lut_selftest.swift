import Foundation

// The managed LUTs' rules with no GPU and no view (DESIGN 2.5.0 §7, RFC edit-presets-and-luts "Verification"):
//  - the `.cube` reader as hostile input (Model/CubeLUT.swift): what it tolerates (a byte-order mark, Windows and old
//    Mac line endings, comments and titles, tabs, a keyword it does not use, DOMAIN_MIN/MAX and LUT_3D_INPUT_RANGE) and
//    each refusal in the design's words (1D, a 1D shaper, too small, too large — before anything is reserved —, rows
//    missing or too many, a row of two numbers, a value that is not a number, an empty domain, a binary file, bytes
//    that are not UTF-8, an empty file, a file over the cap that is never read); and a fuzz over 3,000 files made by
//    damaging a valid one, every one of which parses to a well-formed table or is refused, never a crash;
//  - identity is the content: two files of one table (other comments, line endings, digits, −0) are one id; the
//    managed copy reads back as the same table, and a damaged copy reads as nothing;
//  - the store (Services/LUTStore.swift) on scratch folders: import, duplicate by content whatever the name, rename,
//    encoding, relaunch; remove takes the entry and the copy, and a reference to it is *missing* under the name it was
//    chosen by; importing it again heals the reference; a copy deleted by hand is missing, and importing it again
//    brings it back under its own name; a damaged index set aside, a newer one left read-only, a damaged entry and an
//    unknown key kept through writes; no half-written file beside the index;
//  - the edit: an edit without a LUT is the JSON it was (2.4.2's bytes, its key); one with a LUT round-trips, a
//    malformed reference reads as none; Copy Settings' LUT group pastes it and nothing else, and no Edit Combination
//    carries it; an Edit preset's LUT group is the word `lut`, which the build before this one did not know (so it
//    holds such a preset and never half-applies it), and a preset without it is the JSON that build wrote.
//
//   lut_selftest
//
// `-D LUT_BROKEN_<rule>` compiles a broken rule in, each one red: `restore` (here: an import whose copy was missing not
// brought back under its own name), `dedupe` (the store keys assets by file name), `loading` (LUTStore.swift: a library
// not read yet calls every reference missing, as before 2026-11-25), and the parser's own `count` (CubeLUT.swift: the row
// count not checked). How this test was shown red.

@main struct LUTSelftest {
    nonisolated(unsafe) static var passed = 0
    nonisolated(unsafe) static var failed: [String] = []
    static func expect(_ ok: Bool, _ name: @autoclosure () -> String) {
        if ok { passed += 1 } else { failed.append(name()); print("FAIL: \(name())") }
    }

    @MainActor static func main() async {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("lut-selftest-\(getpid())", isDirectory: true)
        try? FileManager.default.removeItem(at: scratch)
        try! FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        // LUTs are held back in 2.5.0 (`FeatureFlags.luts`, DESIGN 2.5.0 §18): first what holding them back means,
        // then the flag on for this run, so everything hidden stays held to its rules.
        heldBack()
        FeatureFlags.luts = true

        tolerated()
        refused(scratch)
        fuzz()
        identity()
        await store(scratch)
        await fileLevel(scratch)
        edit()
        presets()
        print("LUTs: \(passed) passed, \(failed.count) failed")
        exit(failed.isEmpty ? 0 : 1)
    }

    // MARK: helpers

    static func parse(_ s: String) -> Result<CubeLUT, LUTRefusal> {
        do { return .success(try CubeParser.parse(Data(s.utf8))) } catch let r as LUTRefusal { return .failure(r) } catch {
            return .failure(.unreadable)
        }
    }
    static func refusal(_ s: String) -> LUTRefusal? { if case .failure(let r) = parse(s) { r } else { nil } }
    static func table(_ s: String) -> CubeLUT? { if case .success(let t) = parse(s) { t } else { nil } }

    /// A small table that is not the identity: R and B swapped, so a test of identity cannot pass by accident.
    static let swap = CubeLUT.made(size: 5) { SIMD3($0.z, $0.y, $0.x) }
    static func rows(_ t: CubeLUT) -> [String] {
        stride(from: 0, to: t.values.count, by: 3).map { "\(t.values[$0]) \(t.values[$0 + 1]) \(t.values[$0 + 2])" }
    }

    // MARK: the reader

    static func tolerated() {
        let plain = CubeParser.text(swap)
        expect(table(plain) == swap, "reads its own text back as the same table")
        let windows = "\u{FEFF}# made by a grading app\r\nTITLE \"Swap # not a comment\"\r\n\r\nLUT_3D_SIZE 5\r\n"
            + rows(swap).map { "\t" + $0.replacingOccurrences(of: " ", with: "\t ") + "   # row" }.joined(separator: "\r\n") + "\r\n"
        expect(table(windows) == swap, "a byte-order mark, CRLF, a title, comments at a row's end and tabs are tolerated")
        let oldMac = "LUT_3D_SIZE 5\r" + rows(swap).joined(separator: "\r")
        expect(table(oldMac) == swap, "old Mac line endings, and no line ending at the end")
        let keyword = "LUT_IN_VIDEO_RANGE\nLUT_3D_SIZE 5\nSOME_VENDOR_KEY 1 2\n" + rows(swap).joined(separator: "\n")
        expect(table(keyword) == swap, "a keyword this reader does not use, before the table, is tolerated")
        let domain = "LUT_3D_SIZE 5\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 2 1 4\n" + rows(swap).joined(separator: "\n")
        let d = table(domain)
        expect(d?.domainMax == SIMD3(2, 1, 4) && d?.domainMin == .zero, "DOMAIN_MIN / DOMAIN_MAX read")
        let range = "LUT_3D_INPUT_RANGE -0.5 1.5\nLUT_3D_SIZE 5\n" + rows(swap).joined(separator: "\n")
        expect(table(range)?.domainMin == SIMD3(repeating: -0.5) && table(range)?.domainMax == SIMD3(repeating: 1.5),
               "Resolve's LUT_3D_INPUT_RANGE read as the domain")
        // The domain honoured by the lookup: a table over 0…2 maps 1 to its middle entry.
        if let d = table("LUT_3D_SIZE 2\nDOMAIN_MAX 2 2 2\n" + rows(CubeLUT.made(size: 2) { $0 * 10 }).joined(separator: "\n")) {
            let mid = d.lookup(SIMD3(1, 1, 1))
            expect(abs(mid.x - 5) < 1e-5 && abs(d.lookup(SIMD3(4, 4, 4)).x - 10) < 1e-5,
                   "the lookup maps the domain onto the table, and clamps past it (\(mid))")
        } else { expect(false, "a 2³ table over 0…2 reads") }
        expect(table("LUT_3D_SIZE 2\n" + Array(repeating: "1e-1 .5 +0.25", count: 8).joined(separator: "\n")) != nil,
               "numbers written with an exponent, a leading point and a plus")
    }

    static func refused(_ scratch: URL) {
        let body = rows(swap).joined(separator: "\n")
        expect(refusal("LUT_1D_SIZE 5\n" + body) == .notThreeD, "a 1D table: Not a 3D LUT")
        expect(refusal("LUT_1D_SIZE 5\nLUT_3D_SIZE 5\n" + body) == .notThreeD, "a 1D shaper before a 3D table: Not a 3D LUT")
        expect(refusal(body) == .notThreeD, "rows with no size: Not a 3D LUT")
        expect(refusal("") == .notThreeD && refusal("# only a comment\n") == .notThreeD, "an empty file: Not a 3D LUT")
        expect(refusal("LUT_3D_SIZE 1\n0 0 0") == .tooSmall, "a 1³ table: refused")
        expect(refusal("LUT_3D_SIZE 66\n0 0 0") == .tooLarge, "a 66³ table: Larger than 65 × 65 × 65")
        // Refused before anything is reserved: a size of a million is said at once, not after 3 TB are asked for.
        let t0 = Date()
        expect(refusal("LUT_3D_SIZE 1000000\n0 0 0") == .tooLarge && Date().timeIntervalSince(t0) < 0.5,
               "a size of a million refused at once, before the table is reserved")
        expect(refusal("LUT_3D_SIZE 2.5\n" + body) == .notThreeD, "a size that is not a whole number")
        let short = CubeLUT.identity(size: 33)
        let cut = "LUT_3D_SIZE 33\n" + rows(short).prefix(35_000).joined(separator: "\n")
        expect(refusal(cut) == .incomplete(rows: 35_000, of: 35_937), "a table cut short: The table is incomplete: 35,000 of 35,937 rows")
        expect(LUTRefusal.incomplete(rows: 35_000, of: 35_937).line == "The table is incomplete: 35,000 of 35,937 rows",
               "the design's words (\(LUTRefusal.incomplete(rows: 35_000, of: 35_937).line))")
        expect(refusal("LUT_3D_SIZE 5\n" + body + "\n0 0 0\n0 0 0") == .tooManyRows(rows: 127, of: 125), "two rows too many: said")
        expect(refusal("LUT_3D_SIZE 5\n0.1 0.2\n" + body) == .badRow(1), "a row of two numbers names its row")
        expect(refusal("LUT_3D_SIZE 5\n0.1 0.2 0.3 0.4\n" + body) == .badRow(1), "a row of four numbers names its row")
        expect(refusal("LUT_3D_SIZE 5\n0.1 nan 0.3\n" + body) == .notANumber, "nan: Contains a value that is not a number")
        expect(refusal("LUT_3D_SIZE 5\ninf 0 0\n" + body) == .notANumber, "inf first in a row: not a number")
        expect(refusal("LUT_3D_SIZE 5\n0 1e999 0\n" + body) == .notANumber, "a number past float: not a number")
        expect(refusal("LUT_3D_SIZE 5\n0 0,5 0\n" + body) == .notANumber, "a decimal comma: not a number")
        expect(refusal("LUT_3D_SIZE 5\n" + rows(swap).prefix(10).joined(separator: "\n") + "\nred green blue\n") == .notANumber,
               "a word where a row goes: not a number")
        expect(refusal("LUT_3D_SIZE 5\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 0 1\n" + body) == .emptyDomain, "a degenerate domain: refused")
        expect(refusal("LUT_3D_SIZE 5\nDOMAIN_MAX 1 nan 1\n" + body) == .notANumber, "a domain that is not a number: refused")
        // Finite as a Double, infinite as the Float the pass reads: every pixel the first entry, or NaN (2.5.0 hardening).
        expect(refusal("LUT_3D_SIZE 5\nDOMAIN_MAX 1e39 1 1\n" + body) == .notANumber, "a domain past a float's range: refused")
        expect(refusal("LUT_3D_SIZE 5\nLUT_3D_INPUT_RANGE -1e39 1e39\n" + body) == .notANumber, "an input range past a float's: refused")
        expect(refusal("LUT_3D_SIZE 5\nDOMAIN_MIN -3e38 -3e38 -3e38\nDOMAIN_MAX 3e38 3e38 3e38\n" + body) == .notANumber,
               "a domain whose span a float cannot hold: refused")
        expect(refusal("LUT_3D_SIZE 5\nLUT_3D_SIZE 5\n" + body) == .notThreeD, "two sizes: refused")
        var binary = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 2654435761 >> 7) })
        binary[17] = 0
        expect((try? CubeParser.parse(binary)) == nil && { do { _ = try CubeParser.parse(binary); return false } catch let r as LUTRefusal { return r == .notThreeD } catch { return false } }(),
               "a binary file: Not a 3D LUT")
        var latin = Data("LUT_3D_SIZE 5\n# caf".utf8); latin.append(0xE9); latin.append(contentsOf: Data(("\n" + body).utf8))
        expect({ do { _ = try CubeParser.parse(latin); return false } catch let r as LUTRefusal { return r == .notThreeD } catch { return false } }(),
               "bytes that are not UTF-8: Not a 3D LUT")
        let utf8Title = table("TITLE \"Kodak 2383 — 胶片\"\nLUT_3D_SIZE 5\n" + body)
        expect(utf8Title == swap, "a title in any language is tolerated")
        // Over the cap: refused by its size, never read (a sparse file of 41 MB).
        let big = scratch.appendingPathComponent("big.cube")
        FileManager.default.createFile(atPath: big.path, contents: Data("LUT_3D_SIZE 2\n".utf8))
        if let h = try? FileHandle(forWritingTo: big) { try? h.truncate(atOffset: UInt64(CubeParser.maxFileBytes + (1 << 20))); try? h.close() }
        let t1 = Date()
        do { _ = try CubeParser.parse(contentsOf: big); expect(false, "a file over the cap is refused") } catch let r as LUTRefusal {
            if case .fileTooLarge = r { expect(Date().timeIntervalSince(t1) < 0.2, "a file over the cap refused by its size, unread") }
            else { expect(false, "a file over the cap: \(r)") }
        } catch { expect(false, "a file over the cap: \(error)") }
        expect({ do { _ = try CubeParser.parse(contentsOf: scratch.appendingPathComponent("none.cube")); return false } catch let r as LUTRefusal { return r == .unreadable } catch { return false } }(),
               "a file that is not there: The file could not be read")
        expect({ do { _ = try CubeParser.parse(contentsOf: scratch); return false } catch let r as LUTRefusal { return r == .unreadable } catch { return false } }(),
               "a folder: The file could not be read")
        // Speed: a 65³ table in text, off the main actor in the app.
        let t65 = CubeParser.text(CubeLUT.identity(size: 65))
        let t2 = Date()
        let ok = table(t65) != nil
        let s = Date().timeIntervalSince(t2)
        print("  a 65³ .cube (\(t65.utf8.count / 1_000_000) MB) parsed in \(String(format: "%.2f", s)) s")
        expect(ok && s < 5, "a 65³ table parses (\(String(format: "%.2f", s)) s)")
    }

    /// 3,000 damaged files: each parses to a well-formed table or is refused with a LUTRefusal.
    static func fuzz() {
        let good = Array(CubeParser.text(CubeLUT.made(size: 4) { SIMD3($0.y, $0.z, $0.x) }, title: "fuzz").utf8)
        var rng = SystemRandomNumberGenerator()
        var accepted = 0, refusedCount = 0, other = 0
        for i in 0..<3000 {
            var b = good
            switch i % 7 {
            case 0: b = Array(b.prefix(Int.random(in: 0..<b.count, using: &rng)))                     // truncated
            case 1: for _ in 0..<Int.random(in: 1...8, using: &rng) { b[Int.random(in: 0..<b.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
            case 2: let at = Int.random(in: 0..<b.count, using: &rng); b.insert(contentsOf: (0..<Int.random(in: 1...40, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }, at: at)
            case 3: let at = Int.random(in: 0..<b.count, using: &rng); b.removeSubrange(at..<min(b.count, at + Int.random(in: 1...30, using: &rng)))
            case 4: b = (0..<Int.random(in: 0...2048, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) } // noise
            case 5: let lines = String(decoding: b, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
                    var l = Array(lines); let j = Int.random(in: 0..<l.count, using: &rng); l.insert(l[j], at: j)
                    b = Array(l.joined(separator: "\n").utf8)                                          // a line twice
            default: for _ in 0..<3 { b[Int.random(in: 0..<b.count, using: &rng)] = [0x2D, 0x2E, 0x65, 0x6E, 0x20, 0x0D, 0x23, 0x0A][Int.random(in: 0..<8, using: &rng)] }
            }
            do {
                let t = try CubeParser.parse(Data(b))
                let n = t.size
                if CubeLUT.sizes.contains(n), t.values.count == n * n * n * 3, t.values.allSatisfy(\.isFinite),
                   (0..<3).allSatisfy({ t.domainMax[$0] > t.domainMin[$0] }) { accepted += 1 } else { other += 1 }
            } catch is LUTRefusal { refusedCount += 1 } catch { other += 1 }
        }
        print("  fuzz: 3000 damaged files, \(accepted) well-formed tables, \(refusedCount) refused")
        expect(other == 0 && refusedCount > 2000, "fuzz: every damaged file a well-formed table or a refusal (\(other) neither)")
    }

    // MARK: identity

    static func identity() {
        let a = CubeParser.text(swap)
        let b = "TITLE \"other name\"\r\n# other comment\r\nLUT_3D_SIZE 5\r\n" + rows(swap).map { r in
            r.split(separator: " ").map { v in v == "0.0" ? "-0.000000" : String(format: "%.9f", Double(v)!) }.joined(separator: "  ")
        }.joined(separator: "\r\n")
        expect(table(a)?.id == table(b)?.id && table(a)?.id.count == 32, "one table in two files (other title, comments, endings, digits, −0) is one id")
        expect(table(a)?.id != CubeLUT.identity(size: 5).id, "another table is another id")
        let bytes = swap.normalisedBytes
        expect(CubeLUT.read(bytes, expecting: swap.id) == swap, "the managed copy reads back as the same table")
        var hurt = bytes; hurt[200] ^= 0x40
        expect(CubeLUT.read(hurt, expecting: swap.id) == nil, "a damaged copy reads as nothing (its hash is not its name)")
        expect(CubeLUT.read(Data(bytes.prefix(100)), expecting: swap.id) == nil, "a cut copy reads as nothing")
        expect(CubeLUT.identity(size: 65).bytes == 65 * 65 * 65 * 12, "a 65³ table is \(CubeLUT.identity(size: 65).bytes) bytes as floats")
    }

    // MARK: the store

    @MainActor static func write(_ t: CubeLUT, _ name: String, in folder: URL) -> URL {
        let url = folder.appendingPathComponent(name)
        try! CubeParser.text(t, title: name).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @MainActor static func store(_ scratch: URL) async {
        let files = scratch.appendingPathComponent("files", isDirectory: true)
        try! FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let folder = scratch.appendingPathComponent("LUTs", isDirectory: true)
        let registry = LUTRegistry()
        let lib = LUTLibrary(folder: folder, registry: registry)
        await lib.load()
        expect(lib.assets.isEmpty && lib.canWrite, "no folder: an empty list, writable")

        let kodak = write(swap, "Kodak 2383 D65.cube", in: files)
        let again = write(swap, "copy of kodak.cube", in: files)
        let ident = write(CubeLUT.identity(size: 17), "Identity.cube", in: files)
        let bad = files.appendingPathComponent("broken.cube")
        try! "LUT_1D_SIZE 4\n0 0 0\n".write(to: bad, atomically: true, encoding: .utf8)
        var out = await lib.importFiles([kodak, ident, bad, again], encoding: .srgb)
        expect(out.count == 4 && lib.assets.count == 2, "four files: two LUTs, two refusals (\(out.map(\.line)))")
        expect(out[2].result == .refused(.notThreeD) && out[2].line == "Not a 3D LUT", "the 1D file refused in the design's words")
        expect(out[3].result == .refused(.duplicate(name: "Kodak 2383 D65")) && out[3].line == "Already imported as “Kodak 2383 D65”",
               "the same table under another name: Already imported as “Kodak 2383 D65” (\(out[3].line))")
        expect(lib.outcomes.count == 4, "the lines stay until dismissed")
        lib.dismissOutcomes()
        guard let k = lib.assets.first(where: { $0.name == "Kodak 2383 D65" }) else { expect(false, "Kodak imported"); return }
        expect(k.id == swap.id && k.size == 5 && k.encoding == .srgb && k.detail == "5 × 5 × 5" + Fmt.dot + "sRGB", "the asset: id, size, encoding (\(k.detail))")
        expect(registry.entry(k.id)?.encoding == .srgb && registry.table(k.id) == swap, "the passes find it, and its table, by id")
        out = await lib.importFiles([again], encoding: .displayP3)
        expect(out.first?.result == .refused(.duplicate(name: "Kodak 2383 D65")), "imported again later: a duplicate whatever its name")

        await lib.rename(k.id, to: "  Print film  ")
        await lib.setEncoding(k.id, .rec709)
        expect(lib.asset(k.id)?.name == "Print film" && lib.asset(k.id)?.encoding == .rec709 && registry.entry(k.id)?.encoding == .rec709,
               "renamed and given another encoding; the passes see the encoding")
        // A relaunch before its list is read (2026-11-25): a reference is not known yet — never missing — and the passes'
        // registry says so (`.loading`) until the list is set; then it is the asset again.
        let launching = LUTRegistry(loading: true)
        let relaunched = LUTLibrary(folder: folder, registry: launching)
        let early = LUTReference(id: k.id, name: "Print film")
        expect(relaunched.state(of: early) == .loading(name: "Print film") && !relaunched.isMissing(early)
               && launching.availability(k.id) == .loading && launching.word(early)?.hasSuffix("loading") == true,
               "before the list is read: a reference is not known yet, never missing (\(relaunched.state(of: early)), \(launching.availability(k.id)))")
        await relaunched.load()
        expect(relaunched.assets == lib.assets && relaunched.present == lib.present, "a relaunch reads the same LUTs")
        expect(relaunched.state(of: early) == .available(relaunched.asset(k.id)!) && launching.availability(k.id) == .present
               && launching.availability(String(repeating: "0", count: 32)) == .missing,
               "read: the asset again, and a table it does not hold is missing now")

        // Removed: entry and copy gone; a reference is missing by the name it was chosen under; imported again, healed.
        let ref = LUTReference(id: k.id, name: "Print film", intensity: 80)
        expect(lib.state(of: ref) == .available(lib.asset(k.id)!), "a reference finds its asset")
        await lib.remove(k.id)
        expect(lib.asset(k.id) == nil && !FileManager.default.fileExists(atPath: folder.appendingPathComponent(LUTFiles.tableName(k.id)).path)
               && registry.entry(k.id) == nil, "Remove takes the entry, the copy, and the passes' view of it")
        expect(lib.state(of: ref) == .missing(name: "Print film"), "a reference to it is missing, by its name")
        out = await lib.importFiles([again], encoding: .srgb)
        expect(out.first.map { if case .added(let a) = $0.result { a.id == k.id } else { false } } ?? false
               && lib.state(of: ref) != .missing(name: "Print film"), "imported again (another file of the table): the reference heals")

        // A copy deleted by hand: missing; imported again, back under its own name and encoding.
        guard let back = lib.asset(k.id) else { expect(false, "back"); return }
        await lib.setEncoding(back.id, .displayP3)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(LUTFiles.tableName(back.id)))
        await lib.load()
        expect(lib.asset(back.id) != nil && !lib.present.contains(back.id) && registry.entry(back.id) == nil
               && lib.state(of: ref) == .missing(name: back.name), "a copy deleted by hand: listed, missing, never drawn")
        out = await lib.importFiles([kodak], encoding: .srgb)
        #if LUT_BROKEN_restore
        let restored = false
        #else
        let restored = out.first.map { if case .restored(let a) = $0.result { a.name == back.name && a.encoding == .displayP3 } else { false } } ?? false
        #endif
        expect(restored && lib.present.contains(back.id), "imported again: back under its own name and encoding (\(out.map(\.line)))")

        // A copy damaged on disk (cut short, as a full disk or a sync tool leaves it): missing, as one deleted is — not
        // listed as there while every pass draws without it — and importing it again heals it, never "a duplicate".
        let copy = folder.appendingPathComponent(LUTFiles.tableName(back.id))
        if let whole = try? Data(contentsOf: copy) { try? whole.prefix(whole.count / 2).write(to: copy) }
        await lib.load()
        expect(lib.asset(back.id) != nil && !lib.present.contains(back.id) && registry.entry(back.id) == nil
               && lib.state(of: ref) == .missing(name: back.name), "a copy damaged on disk: listed, missing, never drawn")
        out = await lib.importFiles([kodak], encoding: .srgb)
        expect(out.first.map { if case .restored = $0.result { true } else { false } } ?? false && lib.present.contains(back.id),
               "a damaged copy imported again: restored, not refused as a duplicate (\(out.map(\.line)))")

        let left = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        expect(left == (["index.json"] + lib.assets.map { LUTFiles.tableName($0.id) }).sorted(),
               "the folder holds the index and one copy an asset, nothing half-written (\(left))")
    }

    @MainActor static func fileLevel(_ scratch: URL) async {
        let folder = scratch.appendingPathComponent("LUTs-file", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = folder.appendingPathComponent("index.json")
        let files = scratch.appendingPathComponent("files", isDirectory: true)
        // A damaged entry and an unknown key kept through a write.
        let good = LUTAsset(id: swap.id, name: "Swap", size: 5, encoding: .srgb)
        try! await LUTFiles(folder: folder).write(swap)
        var o = good.object; o["madeWith"] = "a later build"
        let top: [String: Any] = ["version": 1, "luts": [o, ["id": "zz", "name": 3], ["id": String(repeating: "a", count: 32), "name": "Later",
                                                                  "size": 33, "encoding": "acesCct"]]]
        try! JSONSerialization.data(withJSONObject: top).write(to: index)
        let lib = LUTLibrary(folder: folder, registry: LUTRegistry())
        await lib.load()
        expect(lib.assets.map(\.name) == ["Swap"], "a damaged entry and one of an encoding this build lacks are not listed")
        await lib.rename(swap.id, to: "Swapped")
        let after = (try? JSONSerialization.jsonObject(with: Data(contentsOf: index))) as? [String: Any]
        let list = after?["luts"] as? [[String: Any]] ?? []
        expect(list.count == 3 && list[0]["madeWith"] as? String == "a later build" && list[0]["name"] as? String == "Swapped"
               && list[2]["encoding"] as? String == "acesCct", "a write keeps the entries it cannot read, and the keys it does not know")

        // A damaged index: set aside beside itself, the store empty and writable.
        try! Data("{not json".utf8).write(to: index)
        let damaged = LUTLibrary(folder: folder, registry: LUTRegistry())
        await damaged.load()
        let aside = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("index.damaged-") }
        expect(damaged.assets.isEmpty && damaged.canWrite && aside.count == 1 && damaged.error != nil,
               "a damaged index is set aside (\(aside)), said, and the store starts empty and writable")
        let out = await damaged.importFiles([files.appendingPathComponent("Identity.cube")], encoding: .srgb)
        expect(out.first.map { !$0.refused } ?? false && damaged.assets.count == 1, "and it imports")

        // A newer index: left alone, read-only.
        try! JSONSerialization.data(withJSONObject: ["version": 2, "luts": []]).write(to: index)
        let bytes = try? Data(contentsOf: index)
        let newer = LUTLibrary(folder: folder, registry: LUTRegistry())
        await newer.load()
        let refused = await newer.importFiles([files.appendingPathComponent("Identity.cube")], encoding: .srgb)
        expect(!newer.canWrite && refused.isEmpty && (try? Data(contentsOf: index)) == bytes && newer.error != nil,
               "a newer index is left alone: read-only, said, never written")
    }

    // MARK: the edit

    static func json(_ v: some Encodable) -> String {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return String(decoding: try! e.encode(v), as: UTF8.self)
    }

    static func edit() {
        // 2.4.2's Adjustments, as it wrote them: read, written again to the byte, its key unchanged, no LUT.
        // Written by 74e48d50's Adjustments.swift (the format 2.4.2 writes): exposure 0.25, contrast 12, HSL blue -20.
        let old = #"{"blackPoint":0,"brightness":0,"colorBalance":{"highlights":{"hue":0,"luminance":0,"saturation":0},"master":{"hue":0,"luminance":0,"saturation":0},"midtones":{"hue":0,"luminance":0,"saturation":0},"shadows":{"hue":0,"luminance":0,"saturation":0}},"contrast":12,"curves":{"blue":{"points":[[0,0],[1,1]]},"green":{"points":[[0,0],[1,1]]},"luma":{"points":[[0,0],[1,1]]},"parametric":{"blue":{"darks":0,"highlightSplit":0.75,"highlights":0,"lights":0,"midtoneSplit":0.5,"shadowSplit":0.25,"shadows":0},"green":{"darks":0,"highlightSplit":0.75,"highlights":0,"lights":0,"midtoneSplit":0.5,"shadowSplit":0.25,"shadows":0},"luma":{"darks":0,"highlightSplit":0.75,"highlights":0,"lights":0,"midtoneSplit":0.5,"shadowSplit":0.25,"shadows":0},"red":{"darks":0,"highlightSplit":0.75,"highlights":0,"lights":0,"midtoneSplit":0.5,"shadowSplit":0.25,"shadows":0},"rgb":{"darks":0,"highlightSplit":0.75,"highlights":0,"lights":0,"midtoneSplit":0.5,"shadowSplit":0.25,"shadows":0}},"red":{"points":[[0,0],[1,1]]},"rgb":{"points":[[0,0],[1,1]]}},"enabled":true,"exposure":0.25,"highlights":0,"hsl":{"aqua":{"hue":0,"luminance":0,"saturation":0},"blue":{"hue":0,"luminance":0,"saturation":-20},"green":{"hue":0,"luminance":0,"saturation":0},"magenta":{"hue":0,"luminance":0,"saturation":0},"orange":{"hue":0,"luminance":0,"saturation":0},"purple":{"hue":0,"luminance":0,"saturation":0},"red":{"hue":0,"luminance":0,"saturation":0},"yellow":{"hue":0,"luminance":0,"saturation":0}},"saturation":0,"shadows":0,"temperature":0,"tint":0,"vignette":{"amount":0,"midpoint":50},"whitePoint":0}"#
        guard let a = try? JSONDecoder().decode(Adjustments.self, from: Data(old.utf8)) else { expect(false, "2.4.2's edit reads"); return }
        expect(a.lut == nil && !json(a).contains("\"lut\""), "2.4.2's edit reads as no LUT, and is written without one")
        let reread = try! JSONDecoder().decode(Adjustments.self, from: Data(json(a).utf8))
        expect(reread == a && json(reread) == json(a), "written again, it is the same edit to the byte")
        let keyBefore = a.key
        expect(keyBefore == "00faef4a2f543f46", "its key is the one that build made (\(keyBefore)): its edited copies keep their names")
        var b = a; b.lut = LUTReference(id: swap.id, name: "Swap"); b.lut = nil
        expect(b.key == keyBefore && json(b) == json(a), "a LUT chosen and put back to None: the key and the JSON as they were")
        expect(json(Adjustments()) == json(Adjustments.default) && !json(Adjustments()).contains("lut"), "an untouched edit carries no LUT key")

        var c = a
        c.lut = LUTReference(id: swap.id, name: "Swap", on: true, intensity: 80)
        let back = try! JSONDecoder().decode(Adjustments.self, from: Data(json(c).utf8))
        expect(back == c && back.lut?.intensity == 80, "an edit with a LUT round-trips (id, name, on, intensity)")
        expect(c.isActive && c.changedTools.contains(.lut) && c.key != keyBefore, "a LUT is something to draw: active, named, another key")
        // Its table missing: nothing for Layer 2 to do, the reference kept in the saved edit; not known yet: it draws.
        let was = LUTReference.availability
        var only = Adjustments(); only.lut = c.lut
        LUTReference.availability = { _ in .missing }
        let missingNeutral = only.isNeutral(.lut) && !only.isActive && !c.changedTools.contains(.lut) && json(only).contains("\"lut\"") && only.lut?.id == swap.id
        LUTReference.availability = { _ in .loading }
        let loadingDraws = !only.isNeutral(.lut) && only.isActive
        LUTReference.availability = was
        expect(missingNeutral, "a reference whose table is missing is neutral for Layer 2, and stays in the edit")
        expect(loadingDraws, "a reference not known yet (the library not read) is not taken for missing: it draws")
        var off = c; off.lut?.on = false
        var zero = c; zero.lut?.intensity = 0
        expect(off.isNeutral(.lut) && zero.isNeutral(.lut) && off.lut != nil, "off or 0 %: nothing drawn, the choice kept")
        expect(c.summary(.lut) == "Swap · 80 %" && off.summary(.lut) == "Swap · Off" && a.summary(.lut) == "None",
               "Copy Settings' line: \(c.summary(.lut)), \(off.summary(.lut)), \(a.summary(.lut))")
        let wild = #"{"enabled":true,"lut":{"name":"no id","intensity":"high"}}"#
        let read = try? JSONDecoder().decode(Adjustments.self, from: Data(wild.utf8))
        expect(read != nil && read?.lut == nil, "a reference that does not read is no LUT, never a refused edit")
        let later = #"{"enabled":true,"lut":{"id":"abc","name":"X","on":true,"intensity":250,"blend":"soft light"}}"#
        expect((try? JSONDecoder().decode(Adjustments.self, from: Data(later.utf8)))?.lut?.intensity == 100,
               "a later build's reference reads, its intensity held to 0…100")

        // The frame's edit: the LUT inside the adjustments, only when set.
        var e = FrameEdit()
        let plain = json(e)
        e.adjustments.lut = LUTReference(id: swap.id, name: "Swap")
        expect(!plain.contains("\"lut\"") && json(e).contains("\"lut\""), "a frame's saved edit carries the LUT only when one is chosen")
        expect((try? JSONDecoder().decode(FrameEdit.self, from: Data(json(e).utf8)))?.adjustments.lut == e.adjustments.lut, "and reads it back")

        // Copy Settings: the LUT's own group; never in an Edit Combination.
        let clip = SettingsClip(groups: [.lut], settings: e, sourceName: "a")
        let pasted = clip.applied(to: FrameEdit(), picture: PixelSize(width: 30, height: 20))
        expect(pasted.adjustments.lut == e.adjustments.lut && pasted.adjustments.exposure == 0, "a paste of LUT gives the LUT and nothing else")
        var target = FrameEdit(); target.adjustments.lut = LUTReference(id: "kept", name: "Kept")
        let colourOnly = SettingsClip(groups: [.colour], settings: e, sourceName: "a").applied(to: target, picture: PixelSize(width: 30, height: 20))
        expect(colourOnly.adjustments.lut?.id == "kept", "a paste without LUT leaves the target's own")
        let combo = SettingsClip(groups: [.lut, .light], settings: e, sourceName: "a").transferable
        expect(!combo.groups.contains(.lut) && combo.settings.adjustments.lut == nil, "an Edit Combination never carries the LUT")
        expect(ClipboardGroup.offered.contains(.lut) && ClipboardGroup.defaultSelection.contains(.lut), "Copy Settings offers it, ticked with Edit's tools")
    }

    /// **The flag off, as 2.5.0 ships** (DESIGN 2.5.0 §18): nothing offers a LUT, nothing new puts one on a picture, and
    /// what is kept is kept. `broken`: the rule's own check, a flag that hides nothing (`--self-test`).
    @MainActor static func heldBack() {
        let hidesNothing = CommandLine.arguments.contains("--self-test")
        expect(!FeatureFlags.luts, "2.5.0: LUTs are not offered (FeatureFlags.luts is off until a check turns it on)")
        if hidesNothing { FeatureFlags.luts = true }
        defer { FeatureFlags.luts = false }
        let before = failed.count
        expect(!ClipboardGroup.offered.contains(.lut) && !ClipboardGroup.defaultSelection.contains(.lut), "held back: Copy Settings has no LUT group")
        expect(EditPresetGroup.marks == [.light, .curve, .colour], "held back: a preset's row has three marks, Save Preset three groups")
        var a = Adjustments(); a.exposure = 0.5
        a.lut = LUTReference(id: "table", name: "Kept on disk", intensity: 60)
        let p = EditPreset(name: "Warm LUT", groups: [.light, .lut], from: a)
        var target = Adjustments(); target.lut = LUTReference(id: "own", name: "Its own")
        let applied = p.applied(to: target)
        expect(applied.exposure == 0.5 && applied.lut?.id == "own", "held back: a preset's LUT group is not applied, and the picture's own LUT stays")
        expect(p.groups.contains(.lut) && p.adjustments.lut == a.lut && p.replacesLine == "Replaces Light", "held back: the preset keeps its group, and its words do not name it")
        var e = FrameEdit(); e.adjustments = a; e.adjustments.enabled = true
        expect(e.adjustments.lut == a.lut && !e.changedText.contains("LUT"), "held back: an edit keeps its LUT, and Info's Changed row does not name it (\(e.changedText))")
        if hidesNothing {
            // Every one of the above must have failed with the flag hiding nothing.
            let caught = failed.count - before
            failed.removeLast(caught)
            print("LUT held-back self-test: \(caught) of 5 rules caught with the flag hiding nothing")
            if caught != 5 { failed.append("held back: only \(caught) of 5 rules caught a flag that hides nothing") }
        }
    }

    @MainActor static func presets() {
        var a = Adjustments(); a.exposure = 0.5
        a.lut = LUTReference(id: swap.id, name: "Swap", intensity: 60)
        let p = EditPreset(name: "Warm LUT", groups: [.light, .lut], from: a)
        expect(p.adjustments.lut == a.lut && p.adjustments.exposure == 0.5, "a preset of Light and LUT holds both")
        var target = Adjustments(); target.saturation = 20
        let applied = p.applied(to: target)
        expect(applied.lut == a.lut && applied.saturation == 20 && applied.exposure == 0.5, "applied: Light and the LUT replaced, Colour as it was")
        let lightOnly = EditPreset(name: "Light", groups: [.light], from: a)
        expect(lightOnly.adjustments.lut == nil && !json(lightOnly.adjustments).contains("lut"),
               "a preset without the LUT group holds no LUT: the JSON the build before wrote")
        // The build before this one (74e48d50) knew light, curve and colour; a preset holding a word it does not know it
        // holds, never applies, never rewrites (its own rule, `EditPreset.read`).
        let previousBuild: Set<String> = ["light", "curve", "colour"]
        let words = (p.object["groups"] as? [String]) ?? []
        expect(words.contains("lut") && words.contains { !previousBuild.contains($0) }, "a LUT preset's groups name `lut`, which the build before held as newer (\(words))")
        expect(EditPresetGroup.marks == [.light, .curve, .colour, .lut], "the row's four marks: Light · Curve · Colour · LUT")
        expect(EditPreset.replacesLine([.lut]) == "Replaces LUT" && EditPreset.replacesLine([.light, .lut]) == "Replaces Light and LUT"
               && EditPreset.replacesLine([.light, .colour, .lut]) == "Replaces Light, Colour and LUT"
               && EditPreset.replacesLine([.light, .curve, .colour, .lut]) == "Replaces Light, Curve, Colour and LUT",
               "the words for one to four groups (\(EditPreset.replacesLine([.light, .curve, .colour, .lut])))")
        if case .preset(let read) = EditPreset.read(p.object) { expect(read.groups == [.light, .lut] && read.adjustments.lut == a.lut, "this build reads its own LUT preset") }
        else { expect(false, "this build reads its own LUT preset") }
    }
}
