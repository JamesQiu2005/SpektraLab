// In-column browsing, with one scroll surface for thumbnails. Looking at a
// tile, folding a group and searching never ask the session for a new edit.
import SwiftUI

private enum LUTBrowserFocus { case search, grid }

struct LUTManageButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.secondaryText)
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(L("Manage LUTs…")).accessibilityLabel(L("Manage LUTs…"))
        .accessibilityIdentifier("edit.lut.settings")
    }
}

struct LUTBrowser: View {
    static let toolSpace = "edit.lut.controls"
    private struct Room: Equatable {
        var available: Double = 362
        var viewport: Double = 420
    }
    @Environment(\.revealLUTColumn) private var revealColumn
    @State private var room = Room()
    @State private var contentHeight: Double = 362
    let session: OpenFrameSession
    let selected: String?
    let locate: Int
    let manage: () -> Void
    let select: (LUTAsset?) -> Void
    private typealias Group = LUTBrowseGrid.Group
    private typealias Scope = LUTBrowseGrid.Scope
    private var library: LUTLibrary { .shared }
    @State private var query = ""
    @State private var searching = false
    @State private var favorites = false
    @State private var scope: Scope = .all
    @State private var folded: Set<Group> = []
    @State private var larger = false
    @State private var reveal = 0
    @FocusState private var focus: LUTBrowserFocus?

    var body: some View {
        let header = FoldHeader<EmptyView, EmptyView>.height
        let target = LUTBrowseGrid.height(available: room.available, count: library.present.count,
                                          viewport: room.viewport)
        VStack(alignment: .leading, spacing: 5) {
            if !searching || room.viewport >= 245 { toolbar }
            if searching { search }
            GeometryReader { proxy in
                let width = max(1, proxy.size.width - 6)
                let cols = LUTBrowseGrid.columns(width: Double(width) / (larger ? 1.5 : 1))
                let grid = LUTBrowseGrid(library.choiceIndex.matching(query), present: library.present,
                                         columns: cols, scope: scope, onlyFavorites: favorites, folded: folded,
                                         favorite: { $0.favorite }, adobe: { $0.isAdobe }, group: { $0.group })
                LUTGallery(grid: grid, width: width, columns: cols, limit: target, contentHeight: $contentHeight,
                           session: session,
                           selected: selected, reveal: reveal, showSelection: showSelection,
                           select: select, cancelSearch: cancelSearch,
                           focus: $focus, folded: $folded, scope: $scope, favorites: $favorites,
                           query: $query, searching: $searching, larger: $larger)
            }
            .frame(height: LUTBrowseGrid.height(available: room.available, count: library.present.count,
                                                viewport: room.viewport, content: contentHeight))
            // Measure the enclosing Edit viewport, before entering the
            // nested gallery scroll view. Use the controls' local origin:
            // following the current scroll offset would resize the gallery
            // with every wheel event and prevent scrolling past it.
            .onGeometryChange(for: Room.self) { proxy in
                guard let outer = proxy.bounds(of: .scrollView), outer.height > 0 else { return Room() }
                let controls = proxy.frame(in: .named(Self.toolSpace)).minY
                return Room(available: (outer.height - header - controls - 12).rounded(.down),
                            viewport: outer.height.rounded(.down))
            } action: { room = $0 }
            #if DEBUG
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { LUTToolShown.galleryHeight = $0 }
            .onGeometryChange(for: Bool.self) { proxy in
                guard let outer = proxy.bounds(of: .scrollView) else { return false }
                return outer.minY <= 1 && outer.maxY + 1 >= proxy.size.height
            } action: { LUTToolShown.galleryFits = $0 }
            #endif
        }
        // The editor removes this view when its section closes. The scope
        // owns the lifetime of any pending or visible canvas audition.
        .lutAuditionScope(session: session, active: true)
        .onChange(of: locate) { _, _ in showSelection() }
        // Clearing a search with no results first restores the old, short
        // section, then the lazy grid reports its new height. Reveal again
        // after that expansion, without chasing the wheel in a full grid.
        .onChange(of: contentHeight) { before, after in
            if min(after, target) > min(before, target) { revealColumn() }
        }
        .onChange(of: searching) { _, _ in revealColumn() }
        .onChange(of: larger) { _, _ in revealColumn() }
        .onChange(of: folded) { _, _ in revealColumn() }
        .onChange(of: library.groups) { _, names in
            if case .named(let name) = scope, !names.contains(name) { scope = .all }
        }
    }

    private var scopeLabel: String {
        switch scope {
        case .all: L("All LUTs")
        case .imported: L("Imported", as: "a LUT file's outcome")
        case .adobe: "Adobe"
        case .named(let label): label
        }
    }

    private var toolbar: some View {
        HStack(spacing: 5) {
            Menu {
                Picker(L("LUT Groups"), selection: $scope) {
                    Text(L("All LUTs")).tag(Scope.all)
                    Text(L("Imported", as: "a LUT file's outcome")).tag(Scope.imported)
                    Text(verbatim: "Adobe").tag(Scope.adobe)
                    ForEach(library.groups, id: \.self) { name in Text(name).tag(Scope.named(name)) }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(scopeLabel).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .menuIndicator(.hidden).buttonStyle(.plain)
            .font(Theme.Font.ui(12.5, .semibold))
            .accessibilityLabel(L("LUT Groups"))
            .accessibilityValue(scopeLabel)
            .accessibilityIdentifier("edit.lut.groups")
            Spacer(minLength: 0)
            icon(favorites ? "star.fill" : "star", L("Favorites"), active: favorites) { favorites.toggle() }
                .accessibilityIdentifier("edit.lut.favorites")
            icon(larger ? "square.grid.3x3" : "square.grid.2x2",
                 larger ? L("Small Thumbnails") : L("Large Thumbnails")) { larger.toggle() }
                .accessibilityIdentifier("edit.lut.size")
            icon("magnifyingglass", L("Search LUTs"), active: searching) {
                if searching { cancelSearch() }
                else { searching = true; focus = .search }
            }
            .accessibilityIdentifier("edit.lut.search")
            LUTManageButton(action: manage)
        }
        .foregroundStyle(Theme.text)
    }

    private func icon(_ symbol: String, _ label: String, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button {
            session.cancelLUTAudition()
            action()
        } label: {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 28).contentShape(Rectangle())
                .foregroundStyle(active ? Theme.accent : Theme.secondaryText)
        }
        .buttonStyle(.plain).help(label).accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var search: some View {
        HStack(spacing: 5) {
            TextField(L("Search LUTs"), text: $query)
                .textFieldStyle(.plain).autocorrectionDisabled()
                .font(Theme.Font.ui(12.5)).foregroundStyle(Theme.text)
                .focused($focus, equals: .search)
                .accessibilityIdentifier("luts.search")
                .onSubmit { focus = .grid }
                .onKeyPress(.escape) { cancelSearch(); return .handled }
            icon("xmark.circle.fill", L("Clear search")) { cancelSearch() }
        }
        .padding(.leading, 8).background(Theme.card, in: RoundedRectangle(cornerRadius: 7))
    }

    // Reveal after clearing filters in the same update so the destination
    // is back in the lazy grid when its scroll action runs.
    private func showSelection() {
        guard let selected, library.present.contains(selected) else { return }
        cancelSearch()
        favorites = false; scope = .all; folded.removeAll()
        reveal += 1
        revealColumn()
    }

    private func cancelSearch() {
        session.cancelLUTAudition()
        query = ""; searching = false; focus = nil
    }
}

// Cursor movement updates only the visible gallery. Keep it out of the
// parent that searches labels and groups the entire library.
private struct LUTGallery: View {
    private static let start = "lut.browser.top"
    private var library: LUTLibrary { .shared }
    let grid: LUTBrowseGrid
    let width: CGFloat
    let columns: Int
    let limit: CGFloat
    @Binding var contentHeight: Double
    @Environment(\.revealLUTColumn) private var revealColumn
    let session: OpenFrameSession
    let selected: String?
    let reveal: Int
    let showSelection: () -> Void
    let select: (LUTAsset?) -> Void
    let cancelSearch: () -> Void
    @FocusState.Binding var focus: LUTBrowserFocus?
    @Binding var folded: Set<LUTBrowseGrid.Group>
    @Binding var scope: LUTBrowseGrid.Scope
    @Binding var favorites: Bool
    @Binding var query: String
    @Binding var searching: Bool
    @Binding var larger: Bool
    @State private var cursor: String?

    private func title(_ group: LUTBrowseGrid.Group) -> String {
        switch group {
        case .adobe: return "Adobe"
        case .imported: return L("Imported", as: "a LUT file's outcome")
        case .named(let label): return label
        }
    }

    var body: some View {
        let gap = CGFloat(LUTBrowseGrid.gap)
        let cell = max(1, (width - CGFloat(columns - 1) * gap) / CGFloat(columns))
        let tile = LUTBrowseGrid.TileMetrics(width: cell, limit: limit)
        let tracks = Array(repeating: GridItem(.fixed(cell), spacing: gap, alignment: .top), count: columns)
        #if DEBUG
        let _ = record()
        #endif
        return ScrollViewReader { scroll in
            ScrollView(.vertical) {
                // The zero-height scroll target must not introduce the
                // ScrollView's default spacing above the measured content.
                // That gap used to clip the last line of an empty result.
                VStack(spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.start)
                    Group {
                        if grid.sections.isEmpty {
                            Text(L("No matching LUTs"))
                                .font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                                #if DEBUG
                                .onGeometryChange(for: Bool.self) { proxy in
                                    guard let visible = proxy.bounds(of: .scrollView) else { return false }
                                    return visible.minY <= 1 && visible.maxY + 1 >= proxy.size.height
                                } action: { LUTToolShown.emptyTextFits = $0 }
                                .onDisappear { LUTToolShown.emptyTextFits = false }
                                #endif
                                .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 10)
                        } else {
                            LazyVGrid(columns: tracks, alignment: .leading, spacing: 10, pinnedViews: [.sectionHeaders]) {
                                ForEach(grid.sections) { section in
                                    Section {
                                        if !section.folded {
                                            ForEach(section.items) { asset in
                                                LUTTile(session: session, asset: asset, width: cell, metrics: tile,
                                                        chosen: selected == asset.id, pointed: focus == .grid && cursor == asset.id,
                                                        choose: { pick(asset) }, star: { toggleStar(asset) })
                                                .id(asset.id)
                                            }
                                        }
                                    } header: { header(section) }
                                }
                            }
                            .padding(.trailing, 6).padding(.bottom, 4)
                        }
                    }
                    .onGeometryChange(for: Double.self) {
                        tile.measuredHeight($0.size.height, hasPictures: !grid.ids.isEmpty)
                    } action: {
                        if $0 > 0 { contentHeight = $0 }
                    }
                }
            }
            .scrollIndicators(.automatic)
            .focusable().focusEffectDisabled().focused($focus, equals: .grid)
            .accessibilityLabel(L("Choose a LUT"))
            .accessibilityIdentifier("edit.lut.grid")
            .background { if focus == .grid { keys(scroll) } }
            .onAppear { follow(selected, scroll) }
            .onChange(of: selected) { _, id in
                session.cancelLUTAudition()
                if id != cursor { follow(id, scroll) }
            }
            .onChange(of: focus) { _, next in
                if next == .grid && cursor == nil { cursor = grid.ids.first }
            }
            .onChange(of: grid.ids) { _, ids in
                session.cancelLUTAudition()
                if let cursor, !ids.contains(cursor) { self.cursor = nil }
            }
            .onChange(of: scope) { _, _ in resetFilter(scroll) }
            .onChange(of: favorites) { _, _ in resetFilter(scroll) }
            .onChange(of: query) { _, _ in resetFilter(scroll) }
            .onChange(of: columns) { _, _ in
                session.cancelLUTAudition()
                follow(cursor ?? selected, scroll)
            }
            .onChange(of: reveal) { _, _ in follow(selected, scroll) }
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: LUTToolShown.browse)) { n in
                if let command = n.object as? String { drive(command, scroll) }
            }
            .onReceive(NotificationCenter.default.publisher(for: LUTToolShown.search)) { n in
                searching = true; query = n.object as? String ?? ""
            }
            #endif
        }
    }

    private func header(_ section: LUTBrowseGrid.Section) -> some View {
        Button {
            session.cancelLUTAudition()
            if section.folded { folded.remove(section.id) } else { folded.insert(section.id) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: section.folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                Text(title(section.id)).font(Theme.Font.ui(12, .semibold))
                    .lineLimit(1).truncationMode(.middle).help(title(section.id))
                Spacer(minLength: 0)
                Text(verbatim: String(section.items.count)).monospacedDigit().font(Theme.Font.ui(11.5))
            }
            .foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(Theme.background)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(section.folded ? L("Collapsed") : L("Expanded"))
    }

    private func resetFilter(_ scroll: ScrollViewProxy) {
        revealColumn()
        session.cancelLUTAudition()
        folded.removeAll()
        cursor = nil
        scroll.scrollTo(Self.start, anchor: .top)
    }

    private func follow(_ id: String?, _ scroll: ScrollViewProxy) {
        guard let id, grid.ids.contains(id) else { cursor = nil; return }
        cursor = id
        DispatchQueue.main.async { scroll.scrollTo(id, anchor: .center) }
    }

    private func pick(_ asset: LUTAsset) {
        cursor = asset.id
        focus = .grid
        select(asset)
    }

    private func toggleStar(_ asset: LUTAsset) {
        session.cancelLUTAudition()
        Task { _ = await library.setFavorite(asset.id, !asset.favorite) }
    }

    private func move(_ direction: LUTBrowseGrid.Direction, _ scroll: ScrollViewProxy) {
        session.cancelLUTAudition()
        guard let id = grid.step(cursor, direction) else { return }
        focus = .grid
        revealColumn()
        cursor = id
        scroll.scrollTo(id, anchor: .center)
    }

    private func apply() {
        guard let cursor, grid.ids.contains(cursor), let asset = library.asset(cursor) else { return }
        pick(asset)
    }

    @ViewBuilder private func keys(_ scroll: ScrollViewProxy) -> some View {
        // The page normally owns plain arrows. Register only while this grid
        // owns keyboard focus; moving the cursor is never a selection.
        HiddenKeyEquivalent(title: L("LUT") + " ←", key: .leftArrow) { move(.left, scroll) }
        HiddenKeyEquivalent(title: L("LUT") + " →", key: .rightArrow) { move(.right, scroll) }
        HiddenKeyEquivalent(title: L("LUT") + " ↑", key: .upArrow) { move(.up, scroll) }
        HiddenKeyEquivalent(title: L("LUT") + " ↓", key: .downArrow) { move(.down, scroll) }
        HiddenKeyEquivalent(title: L("LUT"), key: .return) { apply() }
        HiddenKeyEquivalent(title: L("Close"), key: .escape) { cancelSearch() }
    }

    #if DEBUG
    private func record() {
        LUTToolShown.choiceRows = grid.ids
        LUTToolShown.cursor = cursor
        LUTToolShown.columns = columns
    }

    private func drive(_ command: String, _ scroll: ScrollViewProxy) {
        switch command {
        case "clear": cancelSearch()
        case "locate": showSelection()
        case "right": move(.right, scroll)
        case "down": move(.down, scroll)
        case "last": move(.last, scroll)
        case "first": move(.first, scroll)
        case "apply": apply()
        case "star": if let cursor, let asset = library.asset(cursor) { toggleStar(asset) }
        case "favorites": favorites.toggle()
        case "size": larger.toggle()
        case "fold":
            if let key = grid.sections.first?.id {
                if !folded.insert(key).inserted { folded.remove(key) }
            }
        default: break
        }
    }
    #endif
}

private struct LUTTile: View {
    let session: OpenFrameSession
    let asset: LUTAsset
    let width: CGFloat
    let metrics: LUTBrowseGrid.TileMetrics
    let chosen: Bool
    let pointed: Bool
    let choose: () -> Void
    let star: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let previewing = session.auditionedLUTID == asset.id
        // Leave the pinned group heading and a caption visible even in
        // large-tile mode. Keep the caption at its normal type size.
        let starLabel = asset.favorite ? L("Remove Favorite") : L("Favorite")
        let underPointer = hovered || session.lutAudition.hoveredAssetID == asset.id
        let showStar = asset.favorite || underPointer || pointed
        ZStack(alignment: .topTrailing) {
            Button(action: choose) {
                VStack(alignment: .leading, spacing: 5) {
                    LUTThumbnail(session: session, asset: asset)
                        .frame(width: width, height: metrics.photo)
                        .background(Theme.plot)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay {
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(chosen ? Theme.accent : Theme.selectionFrame.opacity(pointed ? 1 : underPointer ? 0.6 : 0),
                                              lineWidth: chosen || pointed ? 2 : 1)
                        }
                        .overlay(alignment: .topLeading) {
                            if chosen {
                                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(Theme.onSelection).frame(width: 17, height: 17)
                                    .background(Theme.accent, in: Circle()).padding(5)
                            }
                        }
                        .overlay(alignment: .bottomLeading) {
                            if previewing {
                                Label(L("Preview"), systemImage: "eye")
                                    .font(Theme.Font.ui(11, .semibold)).foregroundStyle(.white)
                                    .lineLimit(1).padding(.horizontal, 6).padding(.vertical, 3)
                                    .background(Color.black.opacity(0.72), in: Capsule())
                                    .padding(5).allowsHitTesting(false).accessibilityHidden(true)
                                    #if DEBUG
                                    .onAppear { LUTToolShown.auditionBadge = asset.id }
                                    .onDisappear {
                                        if LUTToolShown.auditionBadge == asset.id { LUTToolShown.auditionBadge = nil }
                                    }
                                    #endif
                            }
                        }
                        // The rendered thumbnail itself ignores hit testing.
                        // Restrict audition to the photo, never the caption.
                        .overlay {
                            Color.clear.contentShape(Rectangle())
                                .lutAudition(session: session, asset: asset)
                                .accessibilityHidden(true)
                        }
                    Text(asset.name)
                        .font(Theme.Font.ui(12, chosen ? .semibold : .medium))
                        .foregroundStyle(chosen ? Theme.accent : Theme.text)
                        .multilineTextAlignment(.leading)
                        .lineLimit(metrics.lines).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: width, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(asset.name)
            .accessibilityLabel(asset.name)
            .accessibilityValue(previewing ? L("Preview") : "")
            .accessibilityIdentifier("edit.lut.tile." + asset.id)
            #if DEBUG
            .onGeometryChange(for: Int.self) { proxy in
                guard let bounds = proxy.bounds(of: .scrollView),
                      bounds.minY + 26 <= 1, bounds.maxY + 1 >= proxy.size.height else { return 0 }
                return pointed ? 2 : 1
            } action: { state in
                if state > 0 { LUTToolShown.fittingTiles.insert(asset.id) }
                else { LUTToolShown.fittingTiles.remove(asset.id) }
                if state == 2 { LUTToolShown.visibleCursor = asset.id }
                else if LUTToolShown.visibleCursor == asset.id { LUTToolShown.visibleCursor = nil }
            }
            .onDisappear {
                LUTToolShown.fittingTiles.remove(asset.id)
                if LUTToolShown.visibleCursor == asset.id { LUTToolShown.visibleCursor = nil }
            }
            #endif
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .accessibilityAction(named: Text(starLabel), star)
            .contextMenu { Button(starLabel, action: star) }
            Button(action: star) {
                Image(systemName: asset.favorite ? "star.fill" : "star")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(asset.favorite ? Theme.accent : .white)
                    .frame(width: 21, height: 21).background(Color.black.opacity(0.62), in: Circle())
                    .frame(width: 29, height: 29).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(starLabel)
            .accessibilityLabel(starLabel + " " + asset.name)
            .accessibilityIdentifier("edit.lut.star." + asset.id)
            .opacity(showStar ? 1 : 0)
            .allowsHitTesting(showStar)
            #if DEBUG
            .onChange(of: showStar, initial: true) { _, visible in
                if visible { LUTToolShown.visibleStars.insert(asset.id) }
                else { LUTToolShown.visibleStars.remove(asset.id) }
            }
            .onDisappear { LUTToolShown.visibleStars.remove(asset.id) }
            #endif
        }
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: underPointer)
    }
}
