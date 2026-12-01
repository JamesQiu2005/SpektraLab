//  MacPairEntry.swift — a half-frame pair's second frame on the Mac, as rules with no view and no store
//  (design/2.5.0/DESIGN.md §4; docs/prd/2026-11-22-half-frame-pairing.md; docs/rfc/2026-11-22-half-frame-pair-entry.md).
//
//  The second exposure of a half-frame pair almost always sits beside the first in its folder, so the picker opens on
//  that folder (or the collection the browser stands in) and a picture can be dragged straight onto the empty half.
//  Three things are decided here, each with nothing to draw and nothing to ask the helper, so a self-test holds them
//  (`tools/pair_entry_selftest.swift`, compiled with this file and `Model/Localization.swift` alone):
//
//  - **What a drag out of the browser carries** (`MacPictureDrag`): the source and each picture's identity, versioned
//    JSON under a type of the app's own, registered for this process only. The window-wide import drop never takes it:
//    it refuses any drag begun inside the app (`MacDropOffer.verdict` → `.inApp`), and this changes nothing there.
//  - **Which scope the picker opens on** (`MacPairScopeRule.plan`): the browser's folder or collection when it holds the
//    anchor; from All Images (or a collection without the anchor) the anchor's own folder; with neither, the whole
//    catalog or session and no switch. The browser's filter and search are never part of a scope.
//  - **Whether a drag may fill a half** (`MacPairDropRule.refusal`): asked while it hovers, to draw the white frame or
//    the reason, and again at the moment of the fill, after the asynchronous resolve — the slot may have been filled,
//    the pair closed, the source changed or an export begun meanwhile.

import Foundation

// MARK: - the drag's payload

/// One or more pictures dragged out of the library's browser (the grid, in 图库, 冲洗 and 编辑 alike).
struct MacPictureDrag: Codable, Equatable, Sendable {
    /// The item's type: the app's own, never declared to the system, and registered `.ownProcess`.
    static let typeIdentifier = "com.spektralab.mac.library-picture"
    /// Bumped when a field changes meaning. A payload of another version is not read (`decode`): it can only come
    /// from another build of this app still running, and then it is refused as unreadable rather than guessed at.
    static let currentVersion = 1

    struct Picture: Codable, Equatable, Sendable {
        /// The helper's image uuid (`MacImage.ID.image`), and the cell's variant where the image has more than one.
        var image: String
        var variant: String?
        var fileName: String
        /// A pair's or a double's row, or a `.spektrapair`/`.spektradouble` file: a piece, not a photograph.
        var composite: Bool
        /// Its file is not where the library says (a disk away, moved, deleted) as the cell had it when the drag began.
        var offline: Bool
    }

    var version = MacPictureDrag.currentVersion
    /// The library (`MacSource.ID`) the browser was showing when the drag began.
    var source: UUID
    var pictures: [Picture]

    func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// The payload, or nil when the data is not one this build reads.
    static func decode(_ data: Data) -> MacPictureDrag? {
        guard let drag = try? JSONDecoder().decode(MacPictureDrag.self, from: data), drag.version == currentVersion else { return nil }
        return drag
    }
}

// MARK: - why a drop is not taken

enum MacPairDropRefusal: Equatable, Sendable {
    /// More than one picture, or none.
    case notOne
    /// A pair or a double exposure.
    case composite
    /// The picture's file is not where the library says.
    case notConnected
    /// The picture is of another catalog or session than the pair's.
    case otherCatalog
    /// The half holds a frame already: a filled half takes no drop.
    case filled
    /// The pair is no longer there (removed, or another frame is open).
    case noPair
    /// An export batch is reading the pair (AGENTS.md trap 34): its edit must not move under the file being written.
    case exporting
    /// The picture could not be resolved to a frame (its file unreadable, the helper's refusal).
    case unreadable(String)

    /// What the half says while the drag is over it (DESIGN §4), or nil where it says nothing: a filled half and a
    /// pair that has gone take no drop and draw nothing.
    var hoverWords: String? {
        switch self {
        case .notOne: L("Drop one picture")
        case .composite: L("A pair cannot hold a pair or a double exposure")
        case .notConnected: L("This picture is not connected")
        case .otherCatalog: L("From another catalog")
        case .exporting: L("This pair is being exported")
        case .filled, .noPair: nil
        case .unreadable(let why): why
        }
    }
}

/// The half a drag is over, as the moment of asking finds it.
struct MacPairDropTarget: Equatable, Sendable {
    /// The pair is still a pair of the library.
    var pairExists: Bool
    /// The half holds no frame.
    var slotEmpty: Bool
    /// The library the pair's frames are drawn from: the browser's source as the page has it. Nil where it is not
    /// known (a pair with no frame in any library shown), and then any source's picture is taken.
    var source: UUID?
    /// An export batch holds the pair.
    var exportHolds: Bool
}

enum MacPairDropRule {
    /// Why `drag` may not fill the half, or nil when it may. The order is the one a person can act on: what is wrong with
    /// the half first (it takes nothing, whatever is dragged), then what is wrong with what is dragged.
    static func refusal(_ drag: MacPictureDrag?, target: MacPairDropTarget) -> MacPairDropRefusal? {
        guard target.pairExists else { return .noPair }
        guard target.slotEmpty else { return .filled }
        if target.exportHolds { return .exporting }
        guard let drag else { return .unreadable(L("This drag cannot be read")) }
        guard drag.pictures.count == 1, let picture = drag.pictures.first else { return .notOne }
        if let source = target.source, source != drag.source { return .otherCatalog }
        if picture.composite { return .composite }
        if picture.offline { return .notConnected }
        return nil
    }

    /// The white frame's words, centred in the half a drag can fill: the slot's own name (DESIGN §4).
    static func takesWords(left: Bool, turned: Bool) -> String {
        switch (left, turned) {
        case (true, false): L("Drop to fill the left half")
        case (false, false): L("Drop to fill the right half")
        case (true, true): L("Drop to fill the top half")
        case (false, true): L("Drop to fill the bottom half")
        }
    }
}

// MARK: - the picker's scope

/// What the browser stands in, as the scope rule needs it.
enum MacPairBrowsing: Equatable, Sendable {
    /// A folder of the source's folder tree.
    case folder(id: String, title: String)
    /// An album, a group, a project, a smart album the helper evaluates, an import.
    case collection(id: String, title: String)
    /// All Images, In Catalog, the Trash, Recent Captures: nothing that names where a picture was shot.
    case whole
}

/// The picker's scopes: the near one (a folder or a collection), and the whole catalog or session.
struct MacPairScopePlan: Equatable, Sendable {
    enum Near: Equatable, Sendable {
        case folder(id: String, title: String)
        case collection(id: String, title: String)
        var id: String { switch self { case .folder(let id, _), .collection(let id, _): id } }
        var title: String { switch self { case .folder(_, let t), .collection(_, let t): t } }
        var isFolder: Bool { if case .folder = self { true } else { false } }
    }

    /// Nil: no usable folder or collection, so the switch is absent and the picker shows the whole source.
    var near: Near?
    /// The source's name, which the whole scope's subtitle reads.
    var sourceName: String
    var isSession: Bool

    /// The switch's two words: This Folder or This Collection, then Entire Catalog or Entire Session.
    var nearSwitchTitle: String? { near.map { $0.isFolder ? L("This Folder") : L("This Collection") } }
    var entireSwitchTitle: String { isSession ? L("Entire Session") : L("Entire Catalog") }
    /// The empty scope's button.
    var showEntireTitle: String { isSession ? L("Show Entire Session") : L("Show Entire Catalog") }
}

enum MacPairScopeRule {
    /// The picker's scopes for a pair whose anchor is `anchorFolder`'s (nil: the anchor's folder is not a folder of the
    /// source's tree, or there is no anchor). `browsingHoldsAnchor`: the browser's folder or collection holds the anchor
    /// — true with no anchor at all (an empty pair), when the browser's place is all there is to go on.
    static func plan(browsing: MacPairBrowsing, browsingHoldsAnchor: Bool, anchorFolder: (id: String, title: String)?,
                     sourceName: String, isSession: Bool) -> MacPairScopePlan {
        var near: MacPairScopePlan.Near?
        switch browsing {
        case .folder(let id, let title) where browsingHoldsAnchor: near = .folder(id: id, title: title)
        case .collection(let id, let title) where browsingHoldsAnchor: near = .collection(id: id, title: title)
        default: near = anchorFolder.map { .folder(id: $0.id, title: $0.title) }
        }
        return MacPairScopePlan(near: near, sourceName: sourceName, isSession: isSession)
    }

    /// "Yellowstone · 240 pictures": the scope's name and how many pictures it holds, whatever is filtered.
    static func subtitle(name: String, count: Int?) -> String {
        guard let count else { return name }
        return name + " · " + (count == 1 ? L("1 picture") : L("\(count) pictures"))
    }

    /// An empty scope's line (DESIGN §4): nothing in it but the anchor (or nothing at all).
    static func emptyWords(_ near: MacPairScopePlan.Near?, isSession: Bool) -> String {
        switch near {
        case .folder?: L("No other pictures in this folder.")
        case .collection?: L("No other pictures in this collection.")
        case nil: isSession ? L("No other pictures in this session.") : L("No other pictures in this catalog.")
        }
    }

    /// Where the anchor's place is in rows laid out `columns` to a row: the row to scroll to, or nil.
    static func anchorRow(index: Int?, columns: Int) -> Int? {
        guard let index, columns > 0 else { return nil }
        return index / columns
    }
}
