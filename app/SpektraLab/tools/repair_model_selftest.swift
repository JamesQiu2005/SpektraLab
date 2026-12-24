// repair_model_selftest.swift -- 修复's model (the repair layers): what an edit holds, how it is coded, where the library
// keeps it, Copy Settings' 修复 group, the develop's word, the history's steps, and the pair's and double's look.
//
//     python3 tools/gate.py selftest --only repair_model_selftest   # the checks, then their own check
//
//   - an edit with a repair layer (a spot, a line, a find of each kind) round-trips; one without has no `repairs` key;
//     a spot's `found` is written only when set; an entry that does not read as a layer stays unread;
//   - **where the library keeps them**: 2.4.2's coder (its key list) drops a `repairs` key at its next write, so
//     `library.json` never carries it: `RepairShelf` splits it out and joins it back; an entry this build cannot read is
//     written back as it was; a library with no repair makes no file;
//   - the develop's word: "" without an acting layer (none, off, empty, a pair's or a double's piece), and moves with a
//     spot's place, its radius and its shift; a rename does not move it (ChangeDescriber develops on exactly this word);
//   - paste: the 修复 group replaces the target's layers with the source's, new ids, the repairs where they lie; not
//     ticked by default; a clip without the group leaves the target's;
//   - a pair's and a double's look holds none;
//   - the history names a layer made, deleted, renamed, hidden, a find of dust, a spot added and deleted, a find of
//     scratches, a scratch added; a clone added and deleted, a repair moved, its source, its kind, size, soft edge;
//   - **a clone** (`cloneChecks`): its fields round-trip under their own keys; a heal's JSON and word are to the byte what
//     they were before clones; a kind this build does not know leaves the layer unread, kept as it was; the word moves
//     with the kind, the soft edge, the opacity and the order; a paste keeps them all; an Edit Combination holds none.
import CoreGraphics
import Foundation

struct Checker {
    var passed = 0
    var failed = 0
    var quiet = false
    mutating func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        if ok { passed += 1 } else {
            failed += 1
            if !quiet { print("  FAILED: \(what())") }
        }
    }
}

/// 2.4.2's `FrameEdit.CodingKeys` (6ad18046): the keys its coder reads and the only ones it writes back.
let keysOf242: Set<String> = ["schemaVersion", "decoder", "decode", "params", "geometry", "filmEdge", "dateBack", "solvedEV",
                              "placementNeedsFit", "frameSeed", "adjustments", "rawExposureFacts", "printCrop", "filmOff", "hdr",
                              "hdrPeak", "leak", "lens", "layers", "watermarks"]

func through242(_ data: Data) -> [String: Any]? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return o.filter { keysOf242.contains($0.key) }
}

struct Frame: Codable, Equatable { var id: UUID; var edit: FrameEdit }

/// One broken rule at a time, for `--self-test`: each must make a check fail.
struct Rules {
    var name = "the app's"
    var encode: (FrameEdit) -> Data? = { e in let j = JSONEncoder(); j.outputFormatting = [.sortedKeys]; return try? j.encode(e) }
    var split: ([Frame], [UUID: ShelfJSON]) -> (frames: [Frame], record: RepairShelf.Record, made: Int) = {
        RepairShelf.split($0, unread: $1, id: \.id, edit: \.edit)
    }
    var word: (FrameEdit, Bool) -> String = { RepairRules.word($0, isComposite: $1) }
    var paste: (SettingsClip, FrameEdit) -> FrameEdit = { $0.applied(to: $1, picture: PixelSize(width: 3000, height: 2000)) }
    var doubleLook: (FrameEdit) -> FrameEdit = { $0.asDoubleLook }

    static var broken: [Rules] {
        var a = Rules(name: "the edit always writes its repairs' key")
        a.encode = { e in
            let j = JSONEncoder(); j.outputFormatting = [.sortedKeys]
            guard let d = try? j.encode(e), var o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
            if o["repairs"] == nil { o["repairs"] = [Any]() }
            return try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])
        }
        var b = Rules(name: "the library writes the repairs inside the edit")
        b.split = { frames, _ in (frames, RepairShelf.Record(), 0) }
        var c = Rules(name: "the shelf drops an entry it cannot read")
        c.split = { frames, _ in RepairShelf.split(frames, unread: [:], id: \.id, edit: \.edit) }
        var d = Rules(name: "the word leaves out a spot's shift")
        d.word = { e, comp in
            var e = e
            for i in e.repairs.indices { for j in e.repairs[i].spots.indices { e.repairs[i].spots[j].shift = nil } }
            return RepairRules.word(e, isComposite: comp)
        }
        var e = Rules(name: "the word heals a layer switched off")
        e.word = { e, comp in
            var e = e
            for i in e.repairs.indices { e.repairs[i].on = true }
            return RepairRules.word(e, isComposite: comp)
        }
        var f = Rules(name: "the word heals a pair's piece")
        f.word = { e, _ in RepairRules.word(e, isComposite: false) }
        var g = Rules(name: "paste keeps the source's ids")
        g.paste = { clip, target in
            var out = clip.applied(to: target, picture: PixelSize(width: 3000, height: 2000))
            if clip.groups.contains(.repair) { out.repairs = clip.settings.repairs }
            return out
        }
        var i = Rules(name: "a double's look keeps the repairs")
        i.doubleLook = { e in var l = e.asDoubleLook; l.repairs = e.repairs; return l }
        var k = Rules(name: "the word leaves out a clone's soft edge")
        k.word = { e, comp in
            var e = e
            for i in e.repairs.indices { for j in e.repairs[i].spots.indices { e.repairs[i].spots[j].feather = RepairDefaults.feather } }
            return RepairRules.word(e, isComposite: comp)
        }
        var m = Rules(name: "a paste makes a clone a heal")
        m.paste = { clip, target in
            var out = clip.applied(to: target, picture: PixelSize(width: 3000, height: 2000))
            for i in out.repairs.indices { for j in out.repairs[i].spots.indices { out.repairs[i].spots[j].mode = .heal } }
            return out
        }
        return [a, b, c, d, e, f, g, i, k, m]
    }
}

func sample() -> RepairLayer {
    var l = RepairLayer(name: "Repair 1", madeOn: MaskMadeOn(lensCorrection: true, lensWord: ""))
    l.spots = [RepairSpot(centre: MaskPoint(0.25, 0.4), radius: 0.003, shift: RepairShift(0.01, -0.004), found: true),
               RepairSpot(centre: MaskPoint(0.7, 0.2), radius: 0.002)]
    l.lines = [RepairLine(points: [MaskPoint(0.1, 0.1), MaskPoint(0.3, 0.35), MaskPoint(0.5, 0.36)], radius: 0.001,
                          shift: RepairShift(0.0, 0.006), found: true)]
    l.dust = RepairFind(sensitivity: 50, found: 1)
    l.scratches = RepairFind(sensitivity: 60, found: 1, capped: true)
    return l
}

func codingChecks(_ c: inout Checker, _ r: Rules) {
    var e = FrameEdit()
    e.repairs = [sample()]
    let data = r.encode(e)
    let back = data.flatMap { try? JSONDecoder().decode(FrameEdit.self, from: $0) }
    c.expect(back == e, "an edit with a repair layer round-trips")
    let json = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    c.expect(json.contains("\"repairs\":[") && json.contains("\"spots\":[") && json.contains("\"lines\":[")
             && json.contains("\"dust\":{") && json.contains("\"scratches\":{"), "the layer is written under `repairs`, its kinds by name")
    if let o = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
       let layer = (o["repairs"] as? [[String: Any]])?.first, let spots = layer["spots"] as? [[String: Any]] {
        c.expect(spots[0]["found"] as? Bool == true && spots[1]["found"] == nil && spots[1]["shift"] == nil,
                 "a spot's found and shift are written only when set")
        c.expect(layer["version"] as? Int == 1, "the layer writes its version")
    } else { c.expect(false, "the JSON reads") }
    let plain = r.encode(FrameEdit()).map { String(decoding: $0, as: UTF8.self) } ?? ""
    c.expect(!plain.contains("repairs"), "an edit without a repair layer has no `repairs` key (today's JSON)")
    // An entry that does not decode as a layer (a later build's shape) is kept by the shelf as JSON (`shelfChecks`).
    // Packed points as a brush stroke's.
    c.expect(sample().lines[0].unpacked.count == 3 && abs(sample().lines[0].unpacked[1].x - 0.3) < 1e-4, "a line's points unpack")
}

func shelfChecks(_ c: inout Checker, _ r: Rules) {
    let a = UUID(), b = UUID(), gone = UUID()
    var ea = FrameEdit(); ea.repairs = [sample()]
    let frames = [Frame(id: a, edit: ea), Frame(id: b, edit: FrameEdit())]
    // A later build's entry, in a shape this build does not read (no layer's id).
    let later: ShelfJSON = .array([.object(["version": .integer(2), "clone": .object(["from": .string("elsewhere")])])])
    let (bare, record, made) = r.split(frames, [b: later, gone: later])
    c.expect(bare.allSatisfy { $0.edit.repairs.isEmpty }, "library.json's frames carry no repairs")
    c.expect(made == 1 && record.frames[a.uuidString] != nil, "the record holds the frame's layers")
    c.expect(record.frames[b.uuidString] != nil && record.frames[gone.uuidString] == nil,
             "an unread entry is kept while its frame is there, dropped once it is gone")
    // Through the older build: its coder keeps none of it; the record is where it stays.
    let inEdit = (try? JSONEncoder().encode(ea)).flatMap(through242)
    c.expect(inEdit != nil && inEdit?["repairs"] == nil, "2.4.2's coder drops `repairs` at its next write (why the shelf)")
    let encoded = RepairShelf.encode(record)
    let read = RepairShelf.read(encoded)
    c.expect(read.repairs[a] == ea.repairs && read.unread[b] != nil, "the record reads back: the frame's layers, the unread entry")
    let joined = RepairShelf.joined(bare, read, id: \.id, edit: \.edit)
    c.expect(joined[0].edit.repairs == ea.repairs && joined[1].edit.repairs.isEmpty, "the join puts them back by id")
    c.expect(!RepairShelf.writes(entries: 0, made: 0, fileExists: false, unreadable: false),
             "a library with no repair layer makes no repairs.json")
    c.expect(RepairShelf.read(Data("{".utf8)).unreadable, "a file that does not read is said to")
}

func wordChecks(_ c: inout Checker, _ r: Rules) {
    var e = FrameEdit()
    c.expect(r.word(e, false) == "", "no layer: no word (every stamp is what it was)")
    e.repairs = [RepairLayer(name: "Repair 1")]
    c.expect(r.word(e, false) == "", "an empty layer heals nothing: no word")
    e.repairs = [sample()]
    let w = r.word(e, false)
    c.expect(!w.isEmpty, "a layer with repairs has a word")
    c.expect(r.word(e, true) == "", "a pair's or a double's piece heals none")
    var off = e; off.repairs[0].on = false
    c.expect(r.word(off, false) == "", "a layer switched off heals nothing")
    var renamed = e; renamed.repairs[0].name = "Dust"
    c.expect(r.word(renamed, false) == w, "a rename does not move the word")
    var counted = e; counted.repairs[0].dust = RepairFind(sensitivity: 50, found: 7)
    c.expect(r.word(counted, false) == w, "a find's count alone does not move it")
    var moved = e; moved.repairs[0].spots[0].centre.x += 0.001
    var bigger = e; bigger.repairs[0].spots[0].radius *= 1.5
    var shifted = e; shifted.repairs[0].spots[0].shift = RepairShift(-0.01, 0)
    var line = e; line.repairs[0].lines[0].radius *= 2
    c.expect([moved, bigger, shifted, line].allSatisfy { r.word($0, false) != w }, "a spot's place, size, shift and a line's width move it")
    // The page's line while marks wait: its count grouped as every count in the app (2026-11-25: "10000 repairs…").
    let lines = [1, 3, 10_000].map(RepairRules.waitingLine)
    c.expect(lines == ["1 repair not developed yet", "3 repairs not developed yet", "10,000 repairs not developed yet"],
             "Repair's waiting line, its count grouped (\(lines))")
}

func pasteChecks(_ c: inout Checker, _ r: Rules) {
    var source = FrameEdit(); source.repairs = [sample()]
    var target = FrameEdit(); target.repairs = [RepairLayer(name: "Mine")]
    c.expect(!ClipboardGroup.defaultSelection.contains(.repair) && ClipboardGroup.offered.contains(.repair),
             "修复 is offered and not ticked by default")
    let clip = SettingsClip(groups: [.repair], settings: source, sourceName: "a")
    let out = r.paste(clip, target)
    c.expect(out.repairs.count == 1 && out.repairs[0].name == "Repair 1" && out.repairs[0].spots.map(\.centre) == source.repairs[0].spots.map(\.centre),
             "the target's layers replaced by the source's, the repairs where they lie")
    let ids = Set(out.repairs.flatMap { [$0.id] + $0.spots.map(\.id) + $0.lines.map(\.id) })
    let srcIDs = Set(source.repairs.flatMap { [$0.id] + $0.spots.map(\.id) + $0.lines.map(\.id) })
    c.expect(ids.isDisjoint(with: srcIDs), "every pasted id is new")
    let without = r.paste(SettingsClip(groups: [.light], settings: source, sourceName: "a"), target)
    c.expect(without.repairs == target.repairs, "a clip without 修复 leaves the target's")
}

func lookChecks(_ c: inout Checker, _ r: Rules) {
    var e = FrameEdit(); e.repairs = [sample()]
    // A pair's look (`asPairLook`, Engine/PairDevelop.swift) is cleared the same way; it is not compiled here.
    c.expect(r.doubleLook(e).repairs.isEmpty, "a double's look holds no repair layer")
    var whole = e; whole.resetDevelop()
    c.expect(whole.repairs == e.repairs, "the page's reset (resetDevelop) leaves the repairs, as it leaves the layers")
}

func cloneChecks(_ c: inout Checker, _ r: Rules) {
    var e = FrameEdit()
    var l = sample()
    let healJSON = (try? JSONEncoder().encode([l])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    c.expect(!["mode", "feather", "opacity", "made"].contains { healJSON.contains("\"" + $0 + "\":") },
             "a heal is written without a clone's keys: the JSON of the build before")
    e.repairs = [l]
    let healWord = r.word(e, false)
    c.expect(!healWord.contains(",c") && !healWord.contains(",n"), "and its word is what it was: \(healWord)")
    l.spots.append(RepairSpot(centre: MaskPoint(0.5, 0.6), radius: 0.01, shift: RepairShift(0.03, 0), mode: .clone, feather: 0.25, opacity: 0.8, made: 1))
    l.lines.append(RepairLine(points: [MaskPoint(0.2, 0.7), MaskPoint(0.3, 0.7)], radius: 0.004, shift: RepairShift(0, 0.05), mode: .clone, feather: 0, made: 2))
    e.repairs = [l]
    let data = r.encode(e)
    c.expect(data.flatMap { try? JSONDecoder().decode(FrameEdit.self, from: $0) } == e, "a layer with clones round-trips")
    // A kind of a later build: the entry is kept unread, never healed as something it is not.
    let layerJSON = (try? JSONEncoder().encode([l])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    let later = "{\"version\":1,\"frames\":{\"\(UUID().uuidString)\":\(layerJSON.replacingOccurrences(of: "\"clone\"", with: "\"patch\""))}}"
    let read = RepairShelf.read(Data(later.utf8))
    c.expect(read.repairs.isEmpty && read.unread.count == 1, "a kind this build does not know leaves the frame's entry unread, and kept")
    let w = r.word(e, false)
    func moved(_ f: (inout RepairLayer) -> Void) -> Bool { var x = e; f(&x.repairs[0]); return r.word(x, false) != w }
    c.expect(moved { $0.spots[2].mode = .heal } && moved { $0.spots[2].feather = 0.5 } && moved { $0.spots[2].opacity = 1 } && moved { $0.spots[2].made = 3 }
             && moved { $0.lines[1].feather = 0.1 }, "the word moves with a clone's kind, soft edge, opacity and order")
    c.expect(RepairRules.inOrder(l).map(\.id) == [l.spots[0].id, l.spots[1].id, l.lines[0].id, l.spots[2].id, l.lines[1].id],
             "repairs are made in their order, those without a number first")
    c.expect(l.nextMade == 3, "the next by hand is numbered one past the last")
    let clip = SettingsClip(groups: [.repair], settings: e, sourceName: "a")
    let out = r.paste(clip, FrameEdit()).repairs.first
    c.expect(out?.spots[2].mode == .clone && out?.spots[2].feather == 0.25 && out?.spots[2].opacity == 0.8 && out?.spots[2].made == 1
             && out?.spots[2].shift == l.spots[2].shift && out?.lines[1].mode == .clone, "a paste keeps a clone as it is")
    // A repair changed in place, whichever shape it is.
    var changed = l
    changed.changeMark(l.lines[1].id) { $0.opacity = 0.5 }
    changed.changeMark(l.spots[2].id) { $0.move(by: RepairShift(0.1, 0), metric: (1, 0.5)) }
    c.expect(changed.lines[1].opacity == 0.5 && abs(changed.spots[2].centre.x - 0.6) < 1e-12 && changed.spots[0] == l.spots[0], "a repair is changed by its id, the others left")
}

func historyChecks(_ c: inout Checker) {
    func rev(_ l: [RepairLayer]) -> DevelopRevision {
        var e = FrameEdit(); e.repairs = l
        return DevelopRevision(edit: e, pair: nil, sourceDecodes: [:])
    }
    func key(_ a: [RepairLayer], _ b: [RepairLayer]) -> String {
        let l = HistoryFields.label(from: rev(a), to: rev(b))
        return l.key + (l.args.isEmpty ? "" : " " + l.args.joined(separator: ","))
    }
    let p = sample()
    var renamed = p; renamed.name = "Sky"
    var hidden = p; hidden.on = false
    var found = p; found.dust = RepairFind(sensitivity: 70, found: 3); found.spots.append(RepairSpot(centre: MaskPoint(0.5, 0.5), radius: 0.002, found: true))
    var added = p; added.spots.append(RepairSpot(centre: MaskPoint(0.5, 0.5), radius: 0.002))
    var deleted = p; deleted.spots.removeLast()
    var foundLines = p; foundLines.scratches = RepairFind(sensitivity: 80, found: 0); foundLines.lines = []
    var addedLine = p; addedLine.lines.append(RepairLine(points: [MaskPoint(0.2, 0.2), MaskPoint(0.4, 0.4)], radius: 0.001))
    let clone = RepairSpot(centre: MaskPoint(0.5, 0.5), radius: 0.01, shift: RepairShift(0.03, 0), mode: .clone, made: 1)
    var cloned = p; cloned.spots.append(clone)
    func with(_ f: (inout RepairSpot) -> Void) -> RepairLayer { var l = cloned; f(&l.spots[2]); return l }
    var lineMoved = p; lineMoved.lines[0].shift = RepairShift(0.01, 0.01)
    let cases: [(String, [RepairLayer], [RepairLayer], String)] = [
        ("a clone added", [p], [cloned], "%@ · Add Clone Repair 1"),
        ("a clone deleted", [cloned], [p], "%@ · Delete Clone Repair 1"),
        ("a repair moved", [cloned], [with { $0.centre.x += 0.1 }], "%@ · Move Repair Repair 1"),
        ("its source", [cloned], [with { $0.shift = RepairShift(0.05, 0) }], "%@ · Move Source Repair 1"),
        ("a line's source", [p], [lineMoved], "%@ · Move Source Repair 1"),
        ("its kind", [cloned], [with { $0.mode = .heal }], "%@ · Kind of Repair Repair 1"),
        ("its size", [cloned], [with { $0.radius = 0.02 }], "%@ · Repair Size Repair 1"),
        ("its soft edge", [cloned], [with { $0.feather = 0.2 }], "%@ · Feather Repair 1"),
        ("its opacity", [cloned], [with { $0.opacity = 0.2 }], "%@ · Opacity Repair 1"),
        ("a new layer", [], [p], "New Repair Layer"),
        ("a layer deleted", [p], [], "Delete %@ Repair 1"),
        ("a rename", [p], [renamed], "Rename %@ Sky"),
        ("the eye", [p], [hidden], "%@ · Visible Repair 1"),
        ("a find of dust", [p], [found], "%@ · Find Dust Repair 1"),
        ("a spot added", [p], [added], "%@ · Add Dust Spot Repair 1"),
        ("a spot deleted", [p], [deleted], "%@ · Delete Dust Spot Repair 1"),
        ("a find of scratches", [p], [foundLines], "%@ · Find Scratches Repair 1"),
        ("a scratch added", [p], [addedLine], "%@ · Add Scratch Repair 1"),
    ]
    for (what, a, b, want) in cases {
        let got = key(a, b)
        c.expect(got == want, "the history names \(what): \(got)")
    }
}

@main
enum Main {
    @MainActor static func main() {
        func run(_ r: Rules, quiet: Bool) -> Checker {
            var c = Checker(quiet: quiet)
            codingChecks(&c, r)
            shelfChecks(&c, r)
            wordChecks(&c, r)
            pasteChecks(&c, r)
            lookChecks(&c, r)
            cloneChecks(&c, r)
            historyChecks(&c)
            return c
        }
        if CommandLine.arguments.contains("--self-test") {
            var caught = 0
            for rule in Rules.broken {
                if run(rule, quiet: true).failed == 0 { print("  NOT CAUGHT: \(rule.name)") } else { caught += 1 }
            }
            print("repair model self-test: \(caught) of \(Rules.broken.count) broken rules caught")
            exit(caught == Rules.broken.count ? 0 : 1)
        }
        print("  FrameEdit: \(MemoryLayout<FrameEdit>.size) B; repairs held by an array of \(MemoryLayout<[RepairLayer]>.size) B")
        let c = run(Rules(), quiet: false)
        print("repair model checks: \(c.passed) passed, \(c.failed) failed")
        exit(c.failed == 0 ? 0 : 1)
    }
}
