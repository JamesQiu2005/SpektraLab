//  MacPairPicker.swift — the half-frame pair's second frame, chosen near the first (design/2.5.0/DESIGN.md §4).
//
//  Every Mac way into a pair's hole opens this sheet: Make Half-Frame Pair on one picture (`MacLibraryActions.makePair`),
//  Add Frame and Replace on a hole in the 图层 panel and its page (`LayerSheets`). It lists **the library's own rows**,
//  pictures never opened in Develop among them, and a frame is made for the one chosen only after the choice
//  (`CatalogSourcesStore.frames(for:focus:)`), as Develop makes one. The double exposure's sheet is `MacPhotoPicker`.
//
//  **Its scope is a real folder or collection** (`MacPairScopeRule.plan`): the browser's when it holds the anchor, the
//  anchor's own folder from All Images, and always the whole catalog or session beside it — read from the helper a page
//  at a time (`MacScopeRows.swift`) in the browser's order and with none of its filters, never the rows the browser has
//  loaded. It opens scrolled to the anchor's place, which is dimmed, captioned and cannot be picked; a pair or a double
//  is not offered (a piece is not a photograph), and a picture whose file is not there cannot be picked.

import SwiftUI

/// The frame a pair's hole is chosen beside: the picture Make Half-Frame Pair began with, or the pair's other frame.
struct MacPairAnchor: Equatable {
    /// Its row, when the pair begins from one in the browser.
    var image: MacImage.ID?
    /// Its frame in the app's library, when it has one.
    var frame: LibraryFrame.ID?
    /// Its file: what finds its folder and its row in the helper.
    var url: URL?

    static let none = MacPairAnchor()
}

@MainActor @Observable
final class MacPairPickerModel {
    enum Scope: Hashable { case near, entire }

    let anchor: MacPairAnchor
    private(set) var plan: MacPairScopePlan?
    private(set) var scope: Scope = .entire
    /// The scope's cells loaded so far, in the browser's order, pieces left out.
    private(set) var rows: [MacImage] = []
    /// How many images the scope holds; nil until the first page has come.
    private(set) var total: Int?
    private(set) var hasMore = false
    /// The first page of the scope has come (or the scope could not be read).
    private(set) var ready = false
    private(set) var problem: String?
    /// The anchor's cell, once a page holds it: what the sheet scrolls to.
    private(set) var anchorRow: MacImage.ID?
    /// How many pages were asked for, since the sheet opened (a check reads it: the picker pages, it does not load all).
    private(set) var pagesAsked = 0

    @ObservationIgnored private let store: CatalogSourcesStore
    @ObservationIgnored private var query: CatalogSourcesStore.ScopeQuery?
    @ObservationIgnored private var offset = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var anchorImage: String?
    @ObservationIgnored private var paging = false

    /// Images asked of the helper a page: half the browser's, since each picker cell decodes a thumbnail. A check sets
    /// it small to see the paging on a few pictures.
    static var pageSize = 500
    /// How far the anchor is looked for before the sheet shows the scope: 20,000 images, beyond which it opens at the top.
    static let seekPages = 40

    init(store: CatalogSourcesStore, anchor: MacPairAnchor) {
        self.store = store
        self.anchor = anchor
    }

    #if DEBUG
    /// The sheet up now, for a check.
    static weak var shown: MacPairPickerModel?
    #endif

    /// The scopes, then the first one's rows.
    func start() async {
        #if DEBUG
        Self.shown = self
        #endif
        guard let source = store.selectedSource, store.scopeQuery(collection: nil) != nil else {
            // No helper library (the app's own, or none): the rows the store has, as the picker had them.
            rows = store.images.filter { !isPiece($0) }
            total = store.images.count
            ready = true
            return
        }
        if let url = anchor.url { anchorImage = try? await store.helperImage(at: url) }
        if anchorImage == nil, let id = anchor.image, id.source == source.id { anchorImage = id.image }
        let shown = store.tree.find(store.selectedCollectionID)
        let browsing: MacPairBrowsing
        switch shown?.kind {
        case .folder?: browsing = shown.flatMap { $0.id.hasPrefix("volume:") ? nil : $0 }.map { .folder(id: $0.id, title: $0.title) } ?? .whole
        case .album?, .group?, .project?: browsing = shown.map { .collection(id: $0.id, title: $0.title) } ?? .whole
        case .smartAlbum?: browsing = shown.flatMap { $0.isSupported ? $0 : nil }.map { .collection(id: $0.id, title: $0.title) } ?? .whole
        // An import (Recent Imports' child) is a collection; Recent Imports itself, All Images, the Trash are the whole.
        case .recentImports? where shown?.parentID != nil && shown?.children.isEmpty == true:
            browsing = shown.map { .collection(id: $0.id, title: $0.title) } ?? .whole
        default: browsing = .whole
        }
        var holds = anchorImage == nil
        switch browsing {
        case .folder(let id, _), .collection(let id, _):
            if let image = anchorImage, let q = store.scopeQuery(collection: id) { holds = (try? await store.scopeHolds(q, image: image)) ?? false }
        case .whole: break
        }
        let folder = (anchor.url ?? anchorFrameURL).flatMap { store.folderCollection(at: $0.deletingLastPathComponent()) }
        let made = MacPairScopeRule.plan(browsing: browsing, browsingHoldsAnchor: holds, anchorFolder: folder.map { ($0.id, $0.title) },
                                         sourceName: source.name, isSession: source.kind == .session || source.kind == .captureOneSession)
        plan = made
        await choose(made.near == nil ? .entire : .near)
    }

    /// The anchor's file where it came without one: its frame's.
    private var anchorFrameURL: URL? { anchor.frame.flatMap { store.model?.library.frame($0)?.picture.fileURL } }

    /// Another scope: its rows from the top, read until the anchor's place is among them.
    func choose(_ scope: Scope) async {
        guard let plan else { return }
        self.scope = scope
        generation += 1
        let g = generation
        rows = []
        total = nil
        offset = 0
        hasMore = false
        ready = false
        problem = nil
        anchorRow = nil
        query = store.scopeQuery(collection: scope == .near ? plan.near?.id : nil)
        for _ in 0..<Self.seekPages {
            await page(g)
            guard g == generation else { return }
            if anchorRow != nil || !hasMore || problem != nil { break }
        }
        ready = true
    }

    /// The next page, as the grid's last cell shows.
    func loadMore() async {
        guard ready, hasMore, !paging else { return }
        await page(generation)
    }

    private func page(_ g: Int) async {
        guard let query, !paging else { return }
        paging = true
        defer { paging = false }
        pagesAsked += 1
        do {
            let p = try await store.scopePage(query, offset: offset, limit: Self.pageSize)
            guard g == generation else { return }
            offset += p.images
            total = p.total
            hasMore = offset < p.total && p.images > 0
            let fresh = p.cells.filter { !isPiece($0) }
            rows += fresh
            if anchorRow == nil, let hit = fresh.first(where: isAnchor) { anchorRow = hit.id }
        } catch {
            guard g == generation else { return }
            problem = error.localizedDescription
            hasMore = false
        }
    }

    /// A pair's or a double's row: a piece, not a photograph.
    func isPiece(_ image: MacImage) -> Bool {
        image.kind == .pair || ["spektradouble", "spektrapair", "spektratrichrome"].contains(image.url.pathExtension.lowercased())
            || image.develop.flatMap { store.model?.library.frame($0.frameID) }?.isComposite == true
    }

    /// The cell of the picture the pair is chosen beside.
    func isAnchor(_ image: MacImage) -> Bool {
        if let frame = anchor.frame, image.develop?.frameID == frame { return true }
        if anchor.frame == nil, let id = anchor.image { return image.id == id }
        return false
    }

    /// The cells that can be picked: neither the anchor nor a picture whose file is not there.
    func pickable(_ image: MacImage) -> Bool { !isAnchor(image) && !image.isOffline }

    /// Nothing in the scope but the anchor: the empty line and, for a folder or a collection, the way to the whole.
    var isEmpty: Bool { ready && !hasMore && problem == nil && !rows.contains(where: pickable) }

    var subtitle: String {
        guard let plan else { return MacPairScopeRule.subtitle(name: store.selectedSource?.name ?? "", count: total) }
        let name = scope == .near ? (plan.near?.title ?? plan.sourceName) : plan.sourceName
        return MacPairScopeRule.subtitle(name: name, count: total)
    }
}

struct MacPairPicker: View {
    let title: String
    /// "Create", "Add", "Replace".
    let confirm: String
    let anchor: MacPairAnchor
    /// The frames the pair already holds besides the anchor (Replace's own), and what their cells say.
    var marked: Set<LibraryFrame.ID> = []
    var markedText = L("In this pair")
    let close: () -> Void
    let choose: (LibraryFrame.ID) -> Void
    @Environment(AppServices.self) private var services
    @State private var model: MacPairPickerModel?
    @State private var picked: MacImage.ID?
    @State private var working = false

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: title, subtitle: model?.subtitle ?? " ", onClose: close)
            if let model {
                content(model)
            } else {
                Spacer(minLength: 0)
            }
            FoldRule()
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                CapsuleButton(title: L("Cancel"), primary: false, height: 34, width: 110, action: close)
                CapsuleButton(title: confirm, height: 34, width: 110, enabled: picked != nil && !working) {
                    if let picked { create(picked) }
                }
                .accessibilityIdentifier("pair-picker.confirm")
            }
            .padding(.horizontal, 16).frame(height: 58)
        }
        .macPageActions(confirmTitle: confirm, confirmEnabled: picked != nil && !working,
                        confirm: { if let picked { create(picked) } }, cancel: close)
        .accessibilityIdentifier("pair-picker")
        // Keyed by the anchor: a sheet's host can be handed the next ask with this view's state still in it (found by
        // MacPairEntryCheck S6: the second Make Half-Frame Pair showed the first one's folder).
        .task(id: anchor) {
            guard model?.anchor != anchor else { return }
            picked = nil
            let m = MacPairPickerModel(store: services.macLibrary, anchor: anchor)
            model = m
            await m.start()
        }
    }

    @ViewBuilder private func content(_ model: MacPairPickerModel) -> some View {
        if let plan = model.plan, let near = plan.nearSwitchTitle {
            SegmentedSwitch(options: [MacPairPickerModel.Scope.near, .entire],
                            selection: Binding(get: { model.scope }, set: { s in picked = nil; Task { await model.choose(s) } }),
                            title: { $0 == .near ? near : plan.entireSwitchTitle }, segmentWidth: 132)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 10)
                .accessibilityIdentifier("pair-picker.scope")
        }
        if let problem = model.problem, model.rows.isEmpty {
            centred {
                Text(L(shown: problem)).font(Theme.Font.ui(12.5)).foregroundStyle(Theme.danger)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            }
        } else if model.isEmpty {
            centred {
                Text(MacPairScopeRule.emptyWords(model.scope == .near ? model.plan?.near : nil, isSession: model.plan?.isSession ?? false))
                    .font(Theme.Font.ui(13)).foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if model.scope == .near, let plan = model.plan {
                    TextButton(title: plan.showEntireTitle, color: Theme.accent, font: Theme.Font.ui(13, .medium)) {
                        Task { await model.choose(.entire) }
                    }
                    .accessibilityIdentifier("pair-picker.show-entire")
                }
            }
        } else if !model.ready && model.rows.isEmpty {
            centred { ProgressView().controlSize(.small) }
        } else {
            grid(model)
        }
    }

    private func centred<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(spacing: 8) { c() }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func grid(_ model: MacPairPickerModel) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 180), spacing: 8)], spacing: 8) {
                    ForEach(model.rows) { image in cell(image, model).id(image.id) }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            // Opened at the anchor's place, its neighbours either side (DESIGN §4): once, when its page has come.
            .onChange(of: model.ready, initial: true) { _, ready in
                guard ready, let row = model.anchorRow else { return }
                Task { @MainActor in proxy.scrollTo(row, anchor: .center) }
                #if DEBUG
                MacPairPickerProbe.scrolledTo = row
                #endif
            }
        }
    }

    private func cell(_ image: MacImage, _ model: MacPairPickerModel) -> some View {
        let isAnchor = model.isAnchor(image)
        let isMarked = !isAnchor && image.develop.map { marked.contains($0.frameID) } ?? false
        let pickable = model.pickable(image)
        let caption = isAnchor ? L("This picture") : image.isOffline ? L("This picture is not connected") : isMarked ? markedText : image.fileName
        return VStack(spacing: 4) {
            MacFileThumb(url: image.url, box: CGSize(width: 132, height: 92))
                .frame(height: 92)
                .frame(maxWidth: .infinity)
                .opacity(pickable ? 1 : 0.4)
            Text(caption)
                .font(Theme.Font.ui(11.5, isAnchor || isMarked ? .semibold : .regular))
                .foregroundStyle(isAnchor || isMarked ? Theme.text : Theme.secondaryText)
                // Whole, wrapped under the picture: never cut to "…" (PAGES.md rule 4). Until 2026-11-25 one line cut in
                // its middle, which made "This picture is not connected" "This pict…nected" in a 132-point cell.
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(picked == image.id ? Theme.card : .clear))
        .overlay {
            if picked == image.id {
                RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.selectionFrame, lineWidth: 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { guard pickable else { return }; picked = image.id; create(image.id) }
        .onTapGesture { if pickable { picked = image.id } }
        // The store pages: the next page when the last cell shows.
        .onAppear { if image.id == model.rows.last?.id { Task { await model.loadMore() } } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(image.fileName + (isAnchor || isMarked || image.isOffline ? ", " + caption : ""))
        .accessibilityAddTraits(picked == image.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("pair-picker.cell")
    }

    /// The picture's frame, made if it has none, then handed back.
    private func create(_ id: MacImage.ID) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let (frames, _) = try await services.macLibrary.frames(for: [id], focus: id)
                if let frame = frames[id] { choose(frame) }
            } catch {
                MacLibraryActions.shared.refusal = error.localizedDescription
                close()
            }
        }
    }
}

#if DEBUG
/// What the sheet last did that a check cannot read from its model: the cell it scrolled to.
@MainActor enum MacPairPickerProbe {
    static var scrolledTo: MacImage.ID?
}
#endif
