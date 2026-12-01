//  pair_entry_selftest.swift — a half-frame pair's second frame on the Mac (design/2.5.0/DESIGN.md §4): what a drag
//  out of the browser carries, whether it may fill a half, and which scope the picker opens on
//  (Sources/Mac/Layers/MacPairEntry.swift). Compiled with that file and Model/Localization.swift alone: every lookup is
//  English here (LOCALIZATION.md, "The checks stay English").
//
//      tools/selftest.sh            (runs it)
//      swiftc -parse-as-library Sources/Model/Format.swift Sources/Model/Localization.swift \
//          Sources/Mac/Layers/MacPairEntry.swift tools/pair_entry_selftest.swift -o /tmp/p && /tmp/p
//
//  What runs in the app (the store's pages, the fill through `changePair`, Undo, the relaunch, the export) is
//  `tools/pair_entry_check.sh`'s.

import Foundation

final class Checks {
    var failed: [String] = []
    var passed = 0
    func expect(_ ok: Bool, _ what: String) { if ok { passed += 1 } else { failed.append(what) } }
}

let catalog = UUID(), other = UUID()
func picture(_ name: String, composite: Bool = false, offline: Bool = false, variant: String? = nil) -> MacPictureDrag.Picture {
    .init(image: "img-" + name, variant: variant, fileName: name, composite: composite, offline: offline)
}
let one = MacPictureDrag(source: catalog, pictures: [picture("_DSC4777.NEF")])
let open = MacPairDropTarget(pairExists: true, slotEmpty: true, source: catalog, exportHolds: false)

func payload(_ c: Checks) {
    let back = MacPictureDrag.decode(one.encoded())
    c.expect(back == one, "a payload reads back as it was written")
    let variant = MacPictureDrag(source: catalog, pictures: [picture("a.jpg", variant: "v-2")])
    c.expect(MacPictureDrag.decode(variant.encoded())?.pictures.first?.variant == "v-2", "a variant's cell keeps its variant")
    var newer = one
    newer.version = MacPictureDrag.currentVersion + 1
    c.expect(MacPictureDrag.decode(newer.encoded()) == nil, "a payload of another version is not read")
    c.expect(MacPictureDrag.decode(Data("not json".utf8)) == nil, "data that is no payload is not read")
    c.expect(MacPictureDrag.decode(Data("{\"source\":\"x\"}".utf8)) == nil, "a payload missing its fields is not read")
    c.expect(MacPictureDrag.typeIdentifier.hasPrefix("com.spektralab."), "the type is the app's own, never a file type the import drop takes")
}

func dropRule(_ c: Checks) {
    func r(_ d: MacPictureDrag?, _ t: MacPairDropTarget = open) -> MacPairDropRefusal? { MacPairDropRule.refusal(d, target: t) }
    c.expect(r(one) == nil, "one picture of the pair's catalog onto an empty half: taken")
    var t = open
    t.source = nil
    c.expect(r(MacPictureDrag(source: other, pictures: [picture("x")]), t) == nil, "a pair whose library is not known takes a picture of any")

    c.expect(r(MacPictureDrag(source: catalog, pictures: [picture("a"), picture("b")])) == .notOne, "two pictures: Drop one picture")
    c.expect(r(MacPictureDrag(source: catalog, pictures: [])) == .notOne, "no picture: Drop one picture")
    c.expect(r(MacPictureDrag(source: catalog, pictures: [picture("p", composite: true)])) == .composite, "a pair or a double: refused")
    c.expect(r(MacPictureDrag(source: catalog, pictures: [picture("o", offline: true)])) == .notConnected, "an offline picture: not connected")
    c.expect(r(MacPictureDrag(source: other, pictures: [picture("x")])) == .otherCatalog, "a picture of another catalog: refused")
    c.expect(r(nil) == .unreadable(L("This drag cannot be read")), "a payload that could not be read: refused, said")

    t = open; t.slotEmpty = false
    c.expect(r(one, t) == .filled, "a filled half takes no drop")
    c.expect(r(MacPictureDrag(source: other, pictures: [picture("a"), picture("b")]), t) == .filled,
             "…whatever is dragged: the half is said first")
    t = open; t.pairExists = false
    c.expect(r(one, t) == .noPair, "the pair has gone: refused")
    t = open; t.exportHolds = true
    c.expect(r(one, t) == .exporting, "an export batch reading the pair: refused (trap 34)")
    c.expect(r(MacPictureDrag(source: catalog, pictures: [picture("p", composite: true)]), t) == .exporting,
             "…before what is dragged is judged")
    // Two at once, as the moment of the fill sees them: the first fills, so the second meets a filled half.
    t = open
    c.expect(r(one, t) == nil, "a race: the first drop's second ask finds the half empty")
    t.slotEmpty = false
    c.expect(r(one, t) == .filled, "…and the second's finds it filled")

    // What each says while it hovers (DESIGN §4).
    c.expect(MacPairDropRefusal.notOne.hoverWords == "Drop one picture", "the words: one picture")
    c.expect(MacPairDropRefusal.composite.hoverWords == "A pair cannot hold a pair or a double exposure", "the words: a piece")
    c.expect(MacPairDropRefusal.notConnected.hoverWords == "This picture is not connected", "the words: offline")
    c.expect(MacPairDropRefusal.otherCatalog.hoverWords == "From another catalog", "the words: another catalog")
    c.expect(MacPairDropRefusal.filled.hoverWords == nil && MacPairDropRefusal.noPair.hoverWords == nil,
             "a filled half and a pair that has gone draw nothing")
    c.expect(MacPairDropRefusal.exporting.hoverWords != nil, "an export's refusal says so")

    c.expect(MacPairDropRule.takesWords(left: true, turned: false) == "Drop to fill the left half", "the left half's words")
    c.expect(MacPairDropRule.takesWords(left: false, turned: false) == "Drop to fill the right half", "the right half's words")
    c.expect(MacPairDropRule.takesWords(left: true, turned: true) == "Drop to fill the top half", "a turned pair's first half is the top")
    c.expect(MacPairDropRule.takesWords(left: false, turned: true) == "Drop to fill the bottom half", "…and its second the bottom")
}

func scopes(_ c: Checks) {
    let folder = MacPairBrowsing.folder(id: "f-yellowstone", title: "Yellowstone")
    let album = MacPairBrowsing.collection(id: "a-best", title: "Best of 2026")
    let anchorFolder = (id: "f-scans", title: "Scans")
    func plan(_ b: MacPairBrowsing, holds: Bool, anchor: (id: String, title: String)? = anchorFolder, session: Bool = false) -> MacPairScopePlan {
        MacPairScopeRule.plan(browsing: b, browsingHoldsAnchor: holds, anchorFolder: anchor, sourceName: "Travel", isSession: session)
    }

    var p = plan(folder, holds: true)
    c.expect(p.near == .folder(id: "f-yellowstone", title: "Yellowstone") && p.nearSwitchTitle == "This Folder",
             "a physical folder holding the anchor: This Folder, that folder")
    c.expect(p.entireSwitchTitle == "Entire Catalog", "…beside Entire Catalog")
    p = plan(album, holds: true)
    c.expect(p.near == .collection(id: "a-best", title: "Best of 2026") && p.nearSwitchTitle == "This Collection",
             "an album holding the anchor: This Collection")
    p = plan(.whole, holds: true)
    c.expect(p.near == .folder(id: "f-scans", title: "Scans"), "All Images: the anchor's own folder")
    p = plan(folder, holds: false)
    c.expect(p.near == .folder(id: "f-scans", title: "Scans"), "a folder that does not hold the anchor: the anchor's folder instead")
    p = plan(album, holds: false)
    c.expect(p.near?.id == "f-scans", "an album that does not hold the anchor: the anchor's folder instead")
    p = plan(.whole, holds: true, anchor: nil)
    c.expect(p.near == nil && p.nearSwitchTitle == nil, "no usable folder or collection: no switch")
    c.expect(MacPairScopeRule.subtitle(name: p.sourceName, count: 9661) == "Travel · 9661 pictures",
             "…and the subtitle names the source")
    p = plan(album, holds: false, anchor: nil)
    c.expect(p.near == nil, "an album without the anchor, and no anchor folder: no switch")
    p = plan(folder, holds: true, anchor: nil, session: true)
    c.expect(p.near?.id == "f-yellowstone" && p.entireSwitchTitle == "Entire Session" && p.showEntireTitle == "Show Entire Session",
             "a session: Entire Session")

    c.expect(MacPairScopeRule.subtitle(name: "Yellowstone", count: 240) == "Yellowstone · 240 pictures", "the subtitle: name and count")
    c.expect(MacPairScopeRule.subtitle(name: "Yellowstone", count: 1) == "Yellowstone · 1 picture", "…one picture")
    c.expect(MacPairScopeRule.subtitle(name: "Yellowstone", count: nil) == "Yellowstone", "…the count not known yet")
    c.expect(MacPairScopeRule.emptyWords(.folder(id: "f", title: "F"), isSession: false) == "No other pictures in this folder.",
             "an empty folder's line")
    c.expect(MacPairScopeRule.emptyWords(.collection(id: "a", title: "A"), isSession: false) == "No other pictures in this collection.",
             "an empty collection's line")
    c.expect(MacPairScopeRule.emptyWords(nil, isSession: false) == "No other pictures in this catalog.", "an empty catalog's line")
    c.expect(MacPairScopeRule.anchorRow(index: 13, columns: 5) == 2 && MacPairScopeRule.anchorRow(index: nil, columns: 5) == nil,
             "the anchor's row in the grid")
}

@main
enum Main {
    static func main() {
        let c = Checks()
        payload(c)
        dropRule(c)
        scopes(c)
        for f in c.failed { print("  FAIL: \(f)") }
        print("pair entry checks: \(c.passed) passed, \(c.failed.count) failed")
        exit(c.failed.isEmpty ? 0 : 1)
    }
}
