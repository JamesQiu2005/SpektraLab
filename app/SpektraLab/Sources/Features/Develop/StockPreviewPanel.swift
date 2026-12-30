import SwiftUI

struct StockPreviewPanel: View {
    let session: OpenFrameSession
    let strip: StockStrip
    var compact = false
    /// Opens Crop from here (the owner, 2026-10-19: crop has a place in Develop
    /// too, and the develop is cut before the meter, so every card and the
    /// page's own develop are of the cropped picture); nil shows no button.
    var crop: (() -> Void)? = nil
    /// The rows each strip is laid in. One is the host's: the two pills on one line over the film
    /// row and the paper row. More is a wide window's column (the owner, 2026-10-21): the film's pill,
    /// its cards in that many rows, then the paper's pill and its cards, so more of each is seen
    /// at once and still scrolls sideways (`height(rows:compact:)` says what the column can hold).
    var rows = 1
    /// Decode, under the two strips (`DecodeSection`, 2026-10-24): Film Exposure, the white balance
    /// and the curve on the scene, in the place the Film Exposure slider had. Nil draws the slider
    /// alone, as before (a page with no frame to decode).
    var decode: DecodeSection? = nil
    /// The page's status line under the Apply Film Emulation switch: a wide window's, and only with
    /// the film applied (`DevelopWorkspace.developStatusFoot`); nil on the host's page.
    var status: DevelopStatus? = nil
    /// each strip under its own
    /// folding header — since 2026-11-11 Edit › Adjust's (`ColumnSectionHeader`: the chevron at the left, "Film" or
    /// "Paper", its shelf's small pill at the right) — kept across launches (`DevelopPanelPrefs`). A wide window's;
    /// the host's two pills share a line. The column's rows are tight: no gap between them, the cards' row with 8 pt
    /// under it, Apply Film Emulation a 32 pt row with a small switch.
    var foldable = false
    /// The desktop's column (the owner, 2026-11-16; `StockPreviewGrid.swift`, `StockGridPanel.swift`): the height the
    /// column shows of this panel at once, and the column's width. With them the two strips are **grids that
    /// scroll up and down**, each as tall as it was dragged (`StripSplit`); the column still scrolls the panel as
    /// one, Decode under the strips. Nil: the rows, as before.
    var room: CGFloat? = nil
    var width: CGFloat = 0
    private var heights: StockGridHeights { .shared }
    private var prefs: DevelopPanelPrefs { .shared }
    private var filmFolded: Bool { foldable && prefs.filmRowCollapsed }
    private var paperFolded: Bool { foldable && prefs.paperRowCollapsed }
    @State private var visible: Set<String> = []
    /// The shelf each strip is narrowed to (`StockShelf`) by kind; All when the page opens. Favourites is the row's
    /// own and stays once chosen (`StockShelfMemory`), so the shelf a row shows is `filmShelf` / `paperShelf`.
    @State private var filmKind = StockShelf.all
    @State private var paperKind = StockShelf.all
    private var memory: StockShelfMemory { .shared }
    private var filmShelf: StockShelf { memory.shelf(.film, otherwise: filmKind) }
    private var paperShelf: StockShelf { memory.shelf(.paper, otherwise: paperKind) }
    /// This page's claim on what the strip shows (`StripClients`).
    @State private var client = UUID()
    @State private var peek = StockPeek()
    private var mode: StockPreviewMode { DevelopPanelPrefs.shared.stockPreviews }

    private var filmCards: [StockPreviewCard] { filmShelf.cards(strip.filmCards) }
    /// **The film grid's cards** (DESIGN 2.5.0 §17): the shelf's, less what a maker's Edge Print leaves out. The grid's
    /// alone: the rows that scroll sideways have no makers' headers to carry the control, and are not narrowed.
    /// Whether a film has an edge print is `EdgeLook`'s to say, and nobody else's.
    private var hasEdgePrint: (String) -> Bool {
        let gauge = session.edit.filmEdge.format.gauge
        return { EdgeLook.of($0).prints(on: gauge) }
    }
    private var edgeChoices: Set<String> { StockPreviewRules.edgeChoices(filmCards, hasPrint: hasEdgePrint) }
    private var gridFilmCards: [StockPreviewCard] {
        StockPreviewRules.edgeFiltered(filmCards, printOnly: prefs.edgePrintBrands, selected: session.edit.params.filmStock,
                                       hasPrint: hasEdgePrint)
    }
    /// Every paper, those that cannot print the film greyed (`StockPreviewRules.paperShelf`);
    /// live are `strip.paperCards` that also print a film on the film row's shelf.
    private var paperCards: [StockPreviewCard] { paperShelf.cards(allPaperCards) }
    /// The row before its shelf: what the pill's menu is dimmed by, whatever shelf is chosen.
    private var allPaperCards: [StockPreviewCard] {
        StockPreviewRules.paperShelf(under: session.edit.params.filmStock)
    }
    private func serves(_ card: StockPreviewCard) -> Bool {
        card.strip == .film || StockPreviewRules.paperServes(card.stock, filmShelf: filmShelf)
    }
    /// What may be asked for: in the grid, the film cards its makers' choices leave (a card narrowed away is not on
    /// screen, and is not rendered).
    private var cards: [StockPreviewCard] {
        (((room != nil && foldable) || mode != .automatic ? gridFilmCards : filmCards) + paperCards).filter { strip.isLive($0) && serves($0) }
    }
    private var chosenPaper: String { StockPreviewRules.chosenPaper(session.edit.params) }
    /// Under a foldable strip's cards, before the next header.
    static let stripGap: CGFloat = 8
    /// Apply Film Emulation's row in the foldable column: its hairline and its 32 pt line.
    static var switchHeight: CGFloat { FoldRule.height + FoldHeader<EmptyView, EmptyView>.height }

    /// Apply Film Emulation (`OpenFrameSession.appliesFilm`): off, the film and the paper are greyed and the
    /// frame is Apple's own decode. A half-frame pair is a piece of film: it has no switch.
    private var appliesFilm: Bool { session.appliesFilm }
    /// A photograph's alone: a double and a pair are always the film's (the owner, 2026-12-23: hidden on a double).
    private var hasSwitch: Bool { session.frame?.isComposite != true }
    /// The film's cards answer where the film shows: applied, or printed round or over a digital picture (its edge, a
    /// date, a leak), whose stock decides the print. The paper's answer with the film applied alone.
    private var filmLive: Bool { session.filmedEdit.filmShows }

    var body: some View {
        StockPerf.tally.panelBodies += 1
        return Group {
            if room != nil, foldable { gridColumn } else { rowsColumn }
        }
        .onChange(of: session.edit, initial: true) { _, edit in strip.edit = edit }
        .follows(session.edit) { _ in if strip.edit != session.edit { strip.edit = session.edit } }
        .id(mode)
        .onChange(of: mode) { _, _ in peek.cancel(); show() }
        .onChange(of: peek.target) { _, _ in show() }
        .onChange(of: visible) { _, _ in show() }
        .onChange(of: strip.paperCards) { _, _ in show() }
        .onChange(of: filmShelf) { _, _ in show() }
        .onChange(of: prefs.edgePrintBrands) { _, _ in show() }
        .onChange(of: session.edit.params.filmStock) { _, _ in peek.cancel(); show() }
        .onChange(of: appliesFilm) { _, _ in peek.cancel(); show() }
        .onChange(of: paperShelf) { _, _ in show() }
        // A star put on or taken off changes what the Favourites shelf holds.
        .onChange(of: StockPersonal.shared.revision) { _, _ in show() }
        // A folded strip's cards are not on screen: they are not asked for.
        .onChange(of: filmFolded) { _, folded in if folded { peek.cancel(); visible.subtract(filmCards.map(\.slot)) } }
        .onChange(of: paperFolded) { _, folded in if folded { peek.cancel(); visible.subtract(paperCards.map(\.slot)) } }
        // SwiftUI may retain this panel and its unchanged geometry when a
        // different step covers it. Keep the viewport, but release the card
        // references/jobs; on return no preference change is guaranteed.
        .onAppear {
            #if DEBUG
            StockPeek.mounted = peek
            #endif
            show()
        }
        .environment(peek)
        .onDisappear { peek.cancel(); StripClients.release(strip, by: client) }
        // Another frame on the kept page (2.4.0 A2b): its strip, given the edit and asked for the cards on screen; the
        // last frame's strip was let go with its session (`StockStrip.leave`). The shelves back to All, as a page made
        // for the frame opened; the rows' sideways places are kept (the same cards, in the same order).
        .onChange(of: ObjectIdentifier(strip)) { _, _ in
            peek.cancel()
            filmKind = .all; paperKind = .all
            strip.edit = session.edit
            show()
        }
    }

    /// The rows: each strip a row of cards that scrolls sideways, Decode and the switch under them.
    private var rowsColumn: some View {
        VStack(spacing: foldable ? 0 : (compact ? 6 : 10)) {
            // A foldable strip greys its pill and cards itself: its fold still works with the film off.
            Group { strips }.rowEnabled(filmLive || foldable)
            rest
        }
        .padding(.top, foldable ? 0 : 8)
    }

    /// Under the strips: Decode (or the slider alone), Apply Film Emulation, the status line.
    @ViewBuilder private var rest: some View {
        if let decode {
            decode
        } else {
            EditSlider(title: L("Film Exposure"), value: session.binding(\.params.exposureCompensationEV),
                       range: -8...8, text: { Fmt.signed($0) + " EV" }, detentAtRest: true, editing: session.editing(.shoot))
                .padding(.horizontal, 16)
                .rowEnabled(appliesFilm)
        }
        if hasSwitch { filmSwitch }
        if let status { StatusFoot(status: status) }
    }

    // MARK: the desktop's grids

    /// What the two heights are decided in (`StripSplit`): the room the column shows, the two headers and the open
    /// strips' grips, each strip from a maker's header over one row to its cards, and what is left on screen under
    /// strips nobody dragged — Decode's header and its shortest part (its header alone when folded), the switch.
    private var gridRoom: StripSplit.Room {
        let w = Double(width)
        func section(_ cards: [StockPreviewCard], folded: Bool, dragged: Double?, standard: Double) -> StripSplit.Section {
            let groups = StockPreviewRules.groups(cards).map { (headed: !$0.brand.isEmpty, count: $0.cards.count) }
            let list = mode != .automatic
            let layout = StockGridLayout(groups: groups, width: w, list: list)
            let minimum = StockGridRule.padTop + StockGridRule.brandHeader + StockGridRule.gap + layout.rowHeight + StockGridRule.padBottom
            // The first brand may contain just one film. Count intervening headers too.
            let third = list ? layout.rows.prefix(3).last : nil
            let preferred = third.map { $0.top + layout.rowHeight + StockGridRule.padBottom } ?? minimum
            return .init(open: !folded, min: minimum, content: layout.content, dragged: dragged,
                         standard: max(preferred, standard), preferredMin: preferred)
        }
        let header = ColumnSectionHeader<EmptyView>.height
        let grips = (filmFolded ? 0 : StripSplitGrip.height) + (paperFolded ? 0 : StripSplitGrip.height)
        let decodeLeast: CGFloat = decode == nil ? 60 : prefs.decodeCollapsed ? DecodeSection.foldedHeight : DecodeSection.stackedHeight
        let foot = (hasSwitch ? Self.switchHeight : 0) + (status == nil ? 0 : StatusFoot.height)
        return StripSplit.Room(room: Double(room ?? 0), chrome: Double(2 * header + grips), lead: Double(header + StripSplitGrip.height),
                               restMin: Double(decodeLeast + foot),
                               film: section(gridFilmCards, folded: filmFolded, dragged: heights.film, standard: StockGridRule.defaultFilm(width: w)),
                               paper: section(paperCards, folded: paperFolded, dragged: heights.paper, standard: StockGridRule.defaultPaper(width: w)))
    }

    private var gridColumn: some View {
        let layout = gridRoom
        let split = StripSplit.resolve(layout)
        return VStack(spacing: 0) {
            ColumnSectionHeader(title: L("Film"), folded: filmFolded, id: "film",
                                toggleFold: { prefs.filmRowCollapsed.toggle() }) {
                filmPill(small: true).rowEnabled(filmLive)
                if let crop { cropButton(crop).rowEnabled(appliesFilm) }
            }
            if !filmFolded {
                filmGrid(width).frame(height: split.film)
                grip(.film, layout, shown: split.film)
            }
            ColumnSectionHeader(title: L("Paper"), folded: paperFolded, id: "paper",
                                toggleFold: { prefs.paperRowCollapsed.toggle() }) {
                paperPill(small: true).rowEnabled(appliesFilm)
            }
            if !paperFolded {
                paperGrid(width).frame(height: split.paper)
                grip(.paper, layout, shown: split.paper)
            }
            rest
        }
    }

    // A new shelf is a new grid: it starts at its chosen card, or at its first.
    private func filmGrid(_ width: CGFloat) -> some View {
        StockGrid(session: session, strip: strip, cards: gridFilmCards, selected: session.edit.params.filmStock,
                  width: width, name: "film", visible: $visible, mode: mode, peek: peek, active: filmLive, pictured: appliesFilm,
                  edgeChoices: edgeChoices, edgePrintOnly: prefs.edgePrintBrands,
                  setEdge: { brand, filter in prefs.setEdgeFilter(filter, for: brand) }).id(filmShelf)
    }
    private func paperGrid(_ width: CGFloat) -> some View {
        StockGrid(session: session, strip: strip, cards: paperCards, selected: chosenPaper,
                  width: width, name: "paper", visible: $visible, mode: mode, peek: peek, serves: serves, active: appliesFilm).id(paperShelf)
    }

    /// A strip's grip, under its cards: it sizes the strip above it and nothing else (`StripSplit.drag`). Each step
    /// tells the height when the press began and the pointer's travel since, in the page's points (round 4: read in the
    /// window, `StripSplitGrip`). What a drag leaves is kept when it ends.
    private func grip(_ which: StripSplit.Grip, _ layout: StripSplit.Room, shown: Double) -> some View {
        StripSplitGrip(label: which == .film ? L("Film list height") : L("Paper list height"), value: shown,
                       began: {},
                       moved: { start, travel in
                           let height = StripSplit.drag(which, in: layout, from: start, travel: travel)
                           heights.drag(film: which == .film ? height : nil, paper: which == .paper ? height : nil)
                       },
                       ended: { heights.save() })
            .accessibilityIdentifier("v5.develop.grip." + (which == .film ? "film" : "paper"))
    }

    /// The owner, 2026-10-21: "a on / off switch under film exposure called 'apply film emulation'".
    /// In the foldable column a 32 pt row under the hairline, its switch small (2026-11-11, Edit's size).
    @ViewBuilder private var filmSwitch: some View {
        let toggle = SpkToggle(isOn: Binding(get: { session.appliesFilm },
                                             set: { on in session.change { $0.setAppliesFilm(on) } }),
                               size: foldable ? .compact : .regular)
            .accessibilityLabel(L("Apply Film Emulation"))
            .accessibilityIdentifier("v5.develop.apply-film")
        if foldable {
            VStack(spacing: 0) {
                FoldRule()
                HStack {
                    Text(L("Apply Film Emulation")).font(Theme.Font.ui(12.5, .semibold)).foregroundStyle(Theme.text)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    toggle
                }
                .padding(.horizontal, 16)
                .frame(height: FoldHeader<EmptyView, EmptyView>.height)
            }
        } else {
            HStack {
                Text(L("Apply Film Emulation")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text)
                Spacer(minLength: 8)
                toggle
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
        }
    }

    @ViewBuilder private var strips: some View {
            if foldable {
                // Edit › Adjust's folding headers (2026-11-11): the chevron at the left, the strip's name, its
                // shelf's small pill at the right. The pill greys with the film off; the fold still works.
                ColumnSectionHeader(title: L("Film"), folded: filmFolded, id: "film",
                                    toggleFold: { prefs.filmRowCollapsed.toggle() }) {
                    filmPill(small: true).rowEnabled(filmLive)
                    if let crop { cropButton(crop).rowEnabled(appliesFilm) }
                }
                if !filmFolded { filmRow.rowEnabled(filmLive).padding(.bottom, Self.stripGap) }
                ColumnSectionHeader(title: L("Paper"), folded: paperFolded, id: "paper",
                                    toggleFold: { prefs.paperRowCollapsed.toggle() }) {
                    paperPill(small: true).rowEnabled(appliesFilm)
                }
                if !paperFolded { paperRow.rowEnabled(appliesFilm).padding(.bottom, Self.stripGap) }
            } else if rows > 1 {
                HStack(spacing: 8) {
                    filmPill
                    Spacer(minLength: 0)
                    if let crop { cropButton(crop) }
                }.padding(.horizontal, 16)
                filmRow
                HStack {
                    paperPill
                    Spacer(minLength: 0)
                }.padding(.horizontal, 16)
                paperRow
            } else {
                // Both pills whole, and Crop in words where they fit beside it; where they do not
                // (Japanese at an reference device's width: フィルム · すべて, 印画紙 · すべて), Crop is its glyph
                // alone, never a pill cut to "…". English and Chinese always take the first.
                ViewThatFits(in: .horizontal) {
                    pillsRow(cropInWords: true)
                    pillsRow(cropInWords: false)
                }.padding(.horizontal, 16)
                filmRow
                paperRow
            }
    }

    private var filmPill: some View { filmPill(small: false) }
    private var paperPill: some View { paperPill(small: false) }
    private func filmPill(small: Bool) -> some View {
        StockShelfPill(title: L("Film"), shelves: StockShelf.film, shelf: memory.binding(.film, kind: $filmKind), all: strip.filmCards, small: small)
    }
    private func paperPill(small: Bool) -> some View {
        StockShelfPill(title: L("Paper"), shelves: StockShelf.paper, shelf: memory.binding(.paper, kind: $paperKind), all: allPaperCards, small: small)
    }
    // A new shelf is a new row: it starts at its chosen card, or at its first.
    @ViewBuilder private var filmRow: some View {
        if mode == .automatic { automaticFilmRow }
        else { GeometryReader { geo in filmGrid(geo.size.width) }.frame(height: 142) }
    }
    private var automaticFilmRow: some View {
        StockPreviewRow(session: session, strip: strip, cards: filmCards, selected: session.edit.params.filmStock,
                        compact: compact, rows: rows, visible: $visible, active: filmLive, pictured: appliesFilm).id(filmShelf)
    }
    // Always there: under a slide, or a film shelf no paper serves, every card greyed.
    @ViewBuilder private var paperRow: some View {
        if mode == .automatic { automaticPaperRow }
        else { GeometryReader { geo in paperGrid(geo.size.width) }.frame(height: 142) }
    }
    private var automaticPaperRow: some View {
        StockPreviewRow(session: session, strip: strip, cards: paperCards, selected: chosenPaper,
                        compact: compact, rows: rows, visible: $visible, serves: serves, active: appliesFilm).id(paperShelf)
    }

    /// The cards on screen are asked for; none while the film is off — they would be pictures of a film not applied.
    private func show() {
        guard appliesFilm else { StripClients.release(strip, by: client); return }
        guard mode == .automatic || (mode == .onDemand && peek.target != nil) else {
            StripClients.release(strip, by: client)
            return
        }
        StripClients.show(mode.requests(cards, visible: visible, target: peek.target), on: strip, by: client)
    }

    private func pillsRow(cropInWords: Bool) -> some View {
        HStack(spacing: 8) {
            filmPill
            paperPill
            Spacer(minLength: 0)
            if let crop { cropButton(crop, inWords: cropInWords) }
        }
    }

    private func cropButton(_ action: @escaping () -> Void, inWords: Bool = true) -> some View {
        Button(action: action) {
            Group {
                if inWords { Label(L("Crop"), systemImage: "crop") }
                else { Label(L("Crop"), systemImage: "crop").labelStyle(.iconOnly) }
            }
                .font(Theme.Font.ui(13, .semibold)).lineLimit(1)
                .foregroundStyle(Theme.text).padding(.horizontal, 12).frame(height: 30)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(L("Crop"))
        .accessibilityIdentifier("v5.develop.crop")
    }
}

/// The Enlarger page's papers (the owner, 2026-10-20: "the paper display fix
/// that acts like the paper selection in develop, instead of the current,
/// not-uniformed way"): Develop's paper row itself — each card the frame
/// through the chosen film on that paper, the film's own paper wearing its
/// dot, the shelf its pill chose — asking the strip for the cards it shows.
/// Under a slide every paper is there greyed, as in Develop.
struct EnlargerPaperRow: View {
    let session: OpenFrameSession
    let strip: StockStrip
    let shelf: StockShelf
    var compact = false
    @State private var visible: Set<String> = []
    @State private var client = UUID()
    @State private var peek = StockPeek()
    private var mode: StockPreviewMode { DevelopPanelPrefs.shared.stockPreviews }

    private var cards: [StockPreviewCard] {
        shelf.cards(StockPreviewRules.paperShelf(under: session.edit.params.filmStock))
    }

    var body: some View {
        Group {
            if mode == .automatic {
                StockPreviewRow(session: session, strip: strip, cards: cards, selected: StockPreviewRules.chosenPaper(session.edit.params),
                                compact: compact, visible: $visible, active: session.appliesFilm)
            } else {
                GeometryReader { geo in
                    StockGrid(session: session, strip: strip, cards: cards, selected: StockPreviewRules.chosenPaper(session.edit.params),
                              width: geo.size.width, name: "paper", visible: $visible, mode: mode, peek: peek, active: session.appliesFilm)
                }.frame(height: 142)
            }
        }
            .id(shelf).id(mode)
            .onChange(of: mode) { _, _ in peek.cancel(); show() }
            .onChange(of: peek.target) { _, _ in show() }
            .onChange(of: session.edit, initial: true) { _, edit in strip.edit = edit }
        .follows(session.edit) { _ in if strip.edit != session.edit { strip.edit = session.edit } }
            .onChange(of: visible) { _, _ in show() }
            .onChange(of: strip.paperCards) { _, _ in show() }
            .onChange(of: shelf) { _, _ in show() }
            .onChange(of: StockPersonal.shared.revision) { _, _ in show() }
            .onAppear { show() }
            .environment(peek)
            .onDisappear { peek.cancel(); StripClients.release(strip, by: client) }
            // Another frame on the kept page (2.4.0 A2b): its strip, given the edit and asked for the cards on screen.
            .onChange(of: ObjectIdentifier(strip)) { _, _ in peek.cancel(); strip.edit = session.edit; show() }
    }

    private func show() {
        // None while the film is off (Apply Film Emulation): pictures of a film not applied.
        guard session.appliesFilm else { StripClients.release(strip, by: client); return }
        guard mode == .automatic || (mode == .onDemand && peek.target != nil) else {
            StripClients.release(strip, by: client)
            return
        }
        StripClients.show(mode.requests(cards.filter { strip.isLive($0) }, visible: visible, target: peek.target),
                          on: strip, by: client)
    }
}

/// Which page last asked a strip for its cards. Two pages show the strip's
/// cards — Develop's Film & Paper and the Enlarger — and SwiftUI may bring the
/// next one on before it lets the last one go: a page that leaves takes its
/// cards off the strip only while they are still its own, so it never empties
/// what the page after it has just asked for.
@MainActor
enum StripClients {
    private static var owners: [ObjectIdentifier: UUID] = [:]

    static func show(_ cards: [StockPreviewCard], on strip: StockStrip, by client: UUID) {
        #if DEBUG && SPK_ENGINE
        TransitionMarks.mark("strip.show>")
        defer { TransitionMarks.mark("strip.show<") }
        #endif
        owners[ObjectIdentifier(strip)] = client
        strip.show(cards)
    }

    static func release(_ strip: StockStrip, by client: UUID) {
        let key = ObjectIdentifier(strip)
        guard owners[key] == client else { return }
        owners[key] = nil
        strip.show([])
    }
}

extension StockStrip {
    /// Whether a card can be chosen and is rendered: every film card, and a
    /// paper card that can print the chosen film (a colour paper under a
    /// black-and-white film is shown greyed, never asked for).
    func isLive(_ card: StockPreviewCard) -> Bool { card.strip == .film || paperCards.contains(card) }
}

/// A strip's pill, as the Library's collection pill: what it holds and the
/// shelf it is on, a chevron, and the shelves in a menu. A shelf with no
/// card under this film is there and dimmed (a black-and-white film's
/// papers are silver alone). Develop's two strips and the Enlarger's papers wear it.
extension StockShelfMemory {
    /// The pill's shelf: Favourites from the memory, a kind from the page's own state. Choosing a kind ends
    /// Favourites; choosing Favourites leaves the kind alone (All, once it is left).
    func binding(_ row: Row, kind: Binding<StockShelf>) -> Binding<StockShelf> {
        Binding(get: { self.shelf(row, otherwise: kind.wrappedValue) }, set: { chosen in
            self.choose(chosen, on: row)
            kind.wrappedValue = chosen == .favourites ? .all : chosen
        })
    }
}

struct StockShelfPill: View {
    let title: String
    let shelves: [StockShelf]
    @Binding var shelf: StockShelf
    /// Every card of the strip: a shelf with none of them is dimmed.
    let all: [StockPreviewCard]
    /// The Mac column's (2026-11-11): on its strip's folding header, which already names the strip, the shelf alone in
    /// Edit's pill size — 22 pt tall, 11.5 pt type.
    var small = false

    var body: some View {
        Menu {
            ForEach(shelves) { s in
                Button { shelf = s } label: {
                    if s == shelf { Label(s.title, systemImage: "checkmark") } else { Text(s.title) }
                }
                .disabled(!s.holdsStock(in: all))
            }
        } label: {
            if small {
                HStack(spacing: 4) {
                    Text(shelf.title).font(Theme.Font.ui(11.5, .medium)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(Theme.text).padding(.horizontal, 9).frame(height: 22)
                .background(Theme.card, in: Capsule())
                .contentShape(Capsule())
                .fixedSize()
            } else {
                HStack(spacing: 6) {
                    Text(title + " · " + shelf.title).font(Theme.Font.ui(13, .semibold)).lineLimit(1)
                    Icon(.chevronDown, size: 11)
                }
                .foregroundStyle(Theme.text).padding(.horizontal, 12).frame(height: 30)
                .background(Theme.card, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
            }
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(title)
        .accessibilityValue(shelf.title)
        // The last favourite taken off while on its shelf: this row goes back to All. Only Favourites can come to hold
        // nothing under the user's hand; `initial`, as a kept one can open so, and not before the strip has its cards.
        .onChange(of: shelf.holdsStock(in: all), initial: true) { _, holds in
            if !holds, shelf == .favourites, !all.isEmpty { shelf = .all }
        }
    }
}

/// One strip of cards, each the frame through its film and paper: Develop's
/// film and paper rows, and the Enlarger page's papers. Its scrolling is
/// `StripScroller`'s and its card's frame `StripCard`'s, which Format's 尺寸
/// Size strip wears too (`FilmSizeSection`, 2026-11-11).
struct StockPreviewRow: View {
    let session: OpenFrameSession
    let strip: StockStrip
    /// The row's cards, its shelf's, in the strip's order.
    let cards: [StockPreviewCard]
    /// The stock chosen on this row: the frame's film, or its paper.
    let selected: String
    var compact = false
    /// The rows the cards are laid in, top to bottom and then along, as one strip that scrolls sideways.
    var rows = 1
    /// The slots of the cards on screen; the page that holds the row asks for those.
    @Binding var visible: Set<String>
    /// Whether a card is offered beyond what the strip can render (the film row's shelf, for
    /// the papers): one it does not serve is greyed, as a paper that cannot print the film.
    var serves: (StockPreviewCard) -> Bool = { _ in true }
    /// False with Apply Film Emulation off: every card is still and grey — no picture asked for, no
    /// spinner (the owner, 2026-10-21: "It still says it's rotating and that's causing a lot of confusion").
    var active = true
    /// False where the cards answer and show no picture (`StockCardButton.pictured`).
    var pictured = true
    @ScaledMetric(relativeTo: .caption) private var labelSize: CGFloat = 11

    /// The row's height: its cards', 8 pt between them, and the 3 pt either side the selection frame needs.
    static func height(compact: Bool, rows: Int = 1) -> CGFloat {
        StripScroller<String, EmptyView>.height(cardHeight: StripCard<EmptyView>.size(compact: compact).height, rows: rows)
    }

    var body: some View {
        // The scroll target is the stock, not the rendered pair.
        // Changing film keeps paper targets laid out, so scrollTo
        // can reveal its new recommendation in the same update.
        StockPerf.tally.gridBodies += 1
        let byStock = Dictionary(cards.map { ($0.stock, $0) }, uniquingKeysWith: { a, _ in a })
        // The strip's papers once a row, not once a card's question: `paperCards` filters the catalog each time it is
        // read, and each card asked it four times (~40 ms of a switch to another photograph's row, Debug, `sample`).
        let papers = strip.paperCards
        let live: (StockPreviewCard) -> Bool = { [active, serves] card in
            active && (card.strip == .film || papers.contains(card)) && serves(card)
        }
        return StripScroller(ids: cards.map(\.stock), selected: selected,
                             cardHeight: StripCard<EmptyView>.size(compact: compact).height, rows: rows,
                             onPlace: { stock, place in
                                 guard let card = byStock[stock] else { return }
                                 // A greyed card is never asked for: nothing is rendered on a paper that cannot print the film.
                                 if place != .off, live(card) { visible.insert(card.slot) } else { visible.remove(card.slot) }
                             }) { stock in
            if let card = byStock[stock] {
                let chosen = card.stock == selected
                StockCardButton(session: session, strip: strip, card: card, selected: chosen, live: live(card), pictured: pictured) { state, starred in
                    cardView(card, state: state, starred: starred, selected: chosen, live: live(card))
                }
            }
        }
    }

    private func cardView(_ card: StockPreviewCard, state: StockPreviewState?, starred: Bool, selected: Bool, live: Bool) -> some View {
        let stock = StockCatalog.shared.stock(card.stock)
        let size = StripCard<EmptyView>.size(compact: compact)
        return StripCard(compact: compact, selected: selected, live: live) {
            Rectangle().fill(stock?.color ?? Theme.card)
            if let image = state?.image {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: size.width, height: size.height).clipped()
            }
            StripCardCaption(title: card.shownName,
                             size: labelSize) {
                if card.strip == .paper, StockCatalog.shared.isRecommendedPairing(film: card.film, paper: card.stock) {
                    Circle().fill(StockCatalog.shared.stock(card.film)?.color ?? .white).frame(width: 5, height: 5).padding(.bottom, 3)
                }
            }
            if state?.isRendering == true {
                ProgressView().tint(.white).scaleEffect(0.65).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // The card's top right holds a failed card's arrow and a favourite's star, the arrow on the star's left.
            HStack(spacing: 3) {
                if state == .failed { Image(systemName: "arrow.clockwise").font(.system(size: 10)) }
                if starred { StockStar() }
            }
            .padding(5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
    }
}

extension StockPreviewCard {
    /// The name on the card: the stock's short name, or the words of a card that is no stock's (the Digital
    /// Intermediate's, No Paper's).
    var shownName: String {
        StockCatalog.shared.stock(stock)?.shortName
            ?? (isDigitalIntermediate ? L("Digital Intermediate") : isNoPaper ? L("No Paper") : stock)
    }
}

/// A stock card's button, whatever face it wears: a strip's row (`StockPreviewRow`) and the desktop's grid
/// (`StockGrid`) have the one tap, right-click menu and VoiceOver element (out of `StockPreviewRow`, 2026-11-16).
struct StockCardButton<Face: View>: View {
    @Environment(StockPeek.self) private var peek
    @Environment(StockCurveViewer.self) private var viewer
    let session: OpenFrameSession
    let strip: StockStrip
    let card: StockPreviewCard
    let selected: Bool
    /// False: greyed, never chosen and never rendered (a paper that cannot print the film, the film not applied).
    let live: Bool
    /// False: chosen as ever and drawn in the stock's colour alone, no picture and no spinner — the film of a digital
    /// picture's edge print (`FrameEdit.filmShows`): a card's picture would be of a film not applied.
    var pictured = true
    /// Told as a live card is tapped, before what the tap chooses: the grid tells a card chosen under the pointer
    /// from one chosen elsewhere (`StockGridLayout.reveal`).
    var tapped: () -> Void = {}
    /// The card drawn, from what it shows (nil while greyed: nothing is asked for) and whether it is starred.
    @ViewBuilder let face: (StockPreviewState?, Bool) -> Face

    var body: some View {
        StockPerf.tally.cardBodies += 1
        // Each asked once a body: the star is a catalogue lookup and a pattern match on the id (`favouriteID`), which
        // the face, the menu and the VoiceOver name each asked again (a Release `sample`, 2026-11-24).
        let starred = isStarred, state = live && pictured ? strip.state(card) : nil, stockable = card.canBeStarred()
        return Button(action: pick) { face(live && pictured ? state : nil, starred) }
            .buttonStyle(.plain)
            .onKeyPress(.return) { guard live else { return .ignored }; pick(); return .handled }
            .help(accessibilityName(starred: starred))
            .accessibilityLabel(accessibilityName(starred: starred))
            .accessibilityIdentifier("stock-preview." + card.slot)
            .accessibilityValue(state?.isRendering == true ? L("Developing") : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityActions {
                if stockable {
                    Button(favouriteWord(starred)) { toggleFavourite() }
                    curveButton
                }
                if live && pictured { Button(L("Retry")) { strip.refresh() } }
            }
            .contextMenu { menu(starred: starred, stockable: stockable) }
    }

    private func pick() {
        // A greyed card is not chosen. It is not `.disabled` either: a disabled button may take its context menu
        // with it, and a greyed card keeps its Favourite (the rule: "a greyed card still has its menu").
        guard live else { return }
        tapped()
        // The chosen card again changes nothing (`StockPreviewRules.pick`).
        let p = session.edit.params
        switch StockPreviewRules.pick(card, film: p.filmStock, paper: StockPreviewRules.chosenPaper(p)) {
        case .film(let film):
            let slide = catalog.isSlide(film)
            if slide { Log.note(.develop, "slide selected", ["film": film]) }
            session.change { $0.params.load(film: film) }
            if slide { Log.note(.develop, "slide applied", ["film": session.edit.params.filmStock]) }
        case .paper(let paper): session.change { $0.params.print(on: paper) }
        case .digitalIntermediate: session.change { $0.params.scanFilm = false; $0.params.digitalIntermediate = true }
        // The paper stays as it was: "which paper" and "is there a paper" are two questions, as for the DI.
        case .noPaper: session.change { $0.params.scanFilm = true; $0.params.digitalIntermediate = false }
        case nil: break
        }
    }

    private var catalog: StockCatalog { .shared }
    private var isStarred: Bool { card.canBeStarred() && catalog.isFavourite(card.stock) }
    private func favouriteWord(_ starred: Bool) -> String { starred ? L("Unfavourite") : L("Favourite") }
    private func toggleFavourite() {
        guard card.canBeStarred() else { return }
        catalog.setFavourite(card.stock, !isStarred)
    }

    @ViewBuilder private var curveButton: some View {
        if let stock = catalog.stock(card.stock) {
            Button { peek.cancel(); viewer.inspect(stock) } label: {
                Label(L("Characteristic Curve"), systemImage: "chart.xyaxis.line")
            }
        }
    }

    /// The right-click menu (2026-11-15): Favourite on every card of a stock, above Retry
    /// where the card is live. The Digital Intermediate's and No Paper's cards are no stock's: Retry alone, or none.
    @ViewBuilder private func menu(starred: Bool, stockable: Bool) -> some View {
        if stockable {
            curveButton
            Button { toggleFavourite() } label: {
                Label(favouriteWord(starred), systemImage: starred ? "star.slash" : "star")
            }
        }
        if live && pictured { Button(L("Retry")) { strip.refresh() } }
    }

    /// The card's name; a cine stock says so, on a paper card the film's recommended paper says so, and a star.
    private func accessibilityName(starred: Bool) -> String {
        var name: String = catalog.stock(card.stock)?.name ?? card.shownName
        if StockPreviewRules.wearsCinePill(card) { name += L(", cine") }
        if card.strip == .paper, catalog.isRecommendedPairing(film: card.film, paper: card.stock) { name += L(", the film's own paper") }
        if !live {
            if !session.appliesFilm { name += " · " + L("Apply Film Emulation") }
            else if catalog.isSlide(card.film) { name += " · " + L("Slides are scanned without paper.") }
            else if card.isDigitalIntermediate { name += " · " + L("Digital Intermediate requires a colour negative.") }
            else { name += " · " + (catalog.whyNotPrinted(film: card.film, on: card.stock) ?? L("Unavailable with this film filter.")) }
        }
        return name + (starred ? L(", favourite") : "")
    }
}

/// A strip's sideways row of cards (out of `StockPreviewRow`, 2026-11-11, so Format's 尺寸 Size strip is
/// the film and paper rows' own): laid in `rows` rows, scrolled by the wheel and the trackpad, opened on its
/// chosen card, and moved only when a newly chosen card cannot be seen (`StockPreviewRules.reveal`).
struct StripScroller<ID: Hashable, Cell: View>: View {
    let ids: [ID]
    /// The chosen card's id; nil when no card is (a size the strip has no card for).
    let selected: ID?
    let cardHeight: CGFloat
    var rows = 1
    /// Each laid-out card's place in the row's viewport, as it changes: a stock row asks for the cards on screen.
    var onPlace: (ID, StripPlacement) -> Void = { _, _ in }
    @ViewBuilder let cell: (ID) -> Cell
    /// Each laid-out card's place in its row's viewport, by id: whether a
    /// change of the chosen card moves the row (`StockPreviewRules.reveal`).
    @State private var placement: [ID: StripPlacement] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The row's height: its cards', 8 pt between them, and the 3 pt either side the selection frame needs.
    static func height(cardHeight: CGFloat, rows: Int = 1) -> CGFloat {
        CGFloat(rows) * cardHeight + CGFloat(max(rows - 1, 0)) * 8 + 6
    }

    var body: some View {
        GeometryReader { viewport in
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                Group {
                    if rows > 1 {
                        LazyHGrid(rows: Array(repeating: GridItem(.fixed(cardHeight), spacing: 8), count: rows),
                                  spacing: 8) { cells(width: viewport.size.width) }
                    } else {
                        LazyHStack(spacing: 8) { cells(width: viewport.size.width) }
                    }
                }.padding(.horizontal, 16).padding(.vertical, 3)
                // the wheel and the trackpad move the
                // row, wheel down to the right (`MacWheelRow.swift`).
                .macWheelScrollsRow()
            }
            .scrollIndicators(.hidden)
            .onAppear { if let selected { proxy.scrollTo(selected, anchor: .center) } }
            // Only a chosen card the finger cannot see moves (`StockPreviewRules.reveal`):
            // re-centring a tapped card slid its neighbour under the finger. Decided
            // after the update's layout, so a paper row just laid out for a new film
            // reads its cards' places as they now are.
            .onChange(of: selected) { _, id in
                guard let id else { return }
                DispatchQueue.main.async {
                    switch StockPreviewRules.reveal(placement[id]) {
                    case .stay: break
                    case .nearest: withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(id) }
                    case .centre: proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }
        }.frame(height: Self.height(cardHeight: cardHeight, rows: rows))
    }

    /// The cards, laid by the row or the grid that holds them.
    @ViewBuilder private func cells(width: CGFloat) -> some View {
        ForEach(ids, id: \.self) { id in
            cell(id).id(id)
                .onGeometryChange(for: StripPlacement.self) { geo in
                    let rect = geo.frame(in: .scrollView(axis: .horizontal))
                    return .of(minX: rect.minX, maxX: rect.maxX, width: width)
                } action: { place in
                    placement[id] = place
                    onPlace(id, place)
                }
                // A card the lazy row lets go of has no place: a choice of it is brought to the middle.
                .onDisappear { placement[id] = nil }
        }
    }
}

/// A strip's card: its picture under the content, cut to the card's rounded corners, the chosen one
/// ringed, a greyed one still and grey. Develop's film and paper cards, and Format's size cards.
struct StripCard<Content: View>: View {
    var compact = false
    let selected: Bool
    let live: Bool
    @ViewBuilder let content: () -> Content

    static func size(compact: Bool) -> CGSize { compact ? CGSize(width: 96, height: 64) : CGSize(width: 100, height: 84) }

    var body: some View {
        let size = Self.size(compact: compact)
        ZStack(alignment: .bottomLeading) { content() }
            .frame(width: size.width, height: size.height)
            .clipped().clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).stroke(selected ? Theme.selectionFrame : .clear, lineWidth: 2) }
            .saturation(live ? 1 : 0)
            .opacity(live ? 1 : Theme.disabledOpacity)
    }
}

/// A strip card's name: white on the shade at its foot, after whatever leads it (a paper's film dot).
struct StripCardCaption<Leading: View>: View {
    let title: String
    let size: CGFloat
    @ViewBuilder var leading: () -> Leading

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
            HStack(alignment: .bottom, spacing: 3) {
                leading()
                Text(title).font(Theme.Font.ui(size, .semibold))
                    .foregroundStyle(.white).lineLimit(2).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }.padding(6)
        }
    }
}

extension StripCardCaption where Leading == EmptyView {
    init(title: String, size: CGFloat) { self.init(title: title, size: size) { EmptyView() } }
}

/// A single presenter per workspace, independent of the selected frame and of
/// recycled rows. Catalyst can keep a second native window alive after the
/// presenting row is gone. Dismiss this card in the workspace itself.
@MainActor @Observable
final class StockCurveViewer {
    #if DEBUG
    static weak var mounted: StockCurveViewer?
    #endif
    private(set) var stock: Stock?
    func inspect(_ stock: Stock) { self.stock = stock }
    func close() { stock = nil }
}

struct StockCurvePresentation: ViewModifier {
    let viewer: StockCurveViewer

    func body(content: Content) -> some View {
        content
            .environment(viewer)
            .disabled(viewer.stock != nil)
            .allowsHitTesting(viewer.stock == nil)
            .accessibilityHidden(viewer.stock != nil)
            .overlay {
                if let stock = viewer.stock {
                    ZStack {
                        Color.black.opacity(0.35).contentShape(Rectangle()).onTapGesture { viewer.close() }
                        StockCurveCard(stock: stock, close: viewer.close)
                            .id(stock.id)
                            .frame(maxWidth: 510, maxHeight: 372)
                            .background(Theme.background, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.secondaryText.opacity(0.35)))
                            .shadow(color: .black.opacity(0.3), radius: 12)
                            .padding(12)
                            .accessibilityAddTraits(.isModal)
                    }
                }
            }
            #if DEBUG
            .onAppear { StockCurveViewer.mounted = viewer }
            #endif
            .onDisappear { viewer.close() }
    }
}

/// Deliberately has no edit/session reference. A disabled paper's profile can
/// still be read without asking the strip for a preview or selecting the paper.
private struct StockCurveCard: View {
    let stock: Stock
    @State private var curve: StockCurve?
    @State private var loading = true
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Characteristic Curve")).font(Theme.Font.ui(13)).foregroundStyle(Theme.secondaryText)
                    Text(stock.name).font(Theme.Font.ui(18, .semibold)).textSelection(.enabled)
                }
                Spacer()
                Button(L("Done"), action: close).buttonStyle(.bordered).keyboardShortcut(.cancelAction)
            }
            if let curve {
                StockCurveGraph(curve: curve)
                    #if DEBUG && SPK_ENGINE && targetEnvironment(macCatalyst)
                    .onAppear {
                        MacStockGridCheck.visibleCurve = stock.id
                        MacStockGridCheck.doneCurve = close
                    }
                    .onDisappear {
                        MacStockGridCheck.visibleCurve = nil
                        MacStockGridCheck.doneCurve = nil
                        MacStockGridCheck.curveIndex = nil
                    }
                    #endif
                Text(L("Curve source") + " · " + curve.source + ".json")
                    .font(Theme.Font.ui(12)).foregroundStyle(Theme.secondaryText)
                    .textSelection(.enabled)
            } else if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text(L("Curve unavailable")).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(22).foregroundStyle(Theme.text)
        .background { HiddenKeyEquivalent(title: L("Done"), key: .escape, action: close) }
        .task(id: stock.id) {
            let id = stock.id
            let roots = Bundle.main.resourceURL.map { [$0.appendingPathComponent("EngineResources/profiles")] } ?? []
            let result = await Task.detached(priority: .userInitiated) { StockCurve(stock: id, roots: roots) }.value
            guard !Task.isCancelled else { return }
            curve = result
            loading = false
        }
    }
}

/// Readouts snap to the nearest actual exposure sample. Missing values break
/// the trace and display a dash. The legend repeats each colour's line style.
private struct StockCurveGraph: View {
    let curve: StockCurve
    @FocusState private var focused: Bool
    @State private var selected: Int?
    private var index: Int { selected ?? curve.x.count / 2 }
    private var channels: Range<Int> { 0..<curve.channels }
    private var xTitle: String { L("Log Exposure") + " (log₁₀ H)" }
    private var yTitle: String { L("Profile Density") + " (D)" }
    private func ink(_ i: Int) -> Color { curve.channels == 1 ? Theme.text : [Color.red, .green, .blue][i] }
    private func style(_ i: Int) -> StrokeStyle { StrokeStyle(lineWidth: 2, dash: [[], [7, 4], [2, 3]][i]) }
    private func read(_ i: Int) -> String {
        let label = curve.channels == 1 ? "D" : ["R", "G", "B"][i]
        return label + " " + (curve.y[index][i].map { String(format: "%.4f", $0) } ?? "—")
    }
    private var value: String {
        ([String(format: "log₁₀ H %.4f", curve.x[index])] + channels.map(read)).joined(separator: ", ")
    }
    private func move(_ step: Int) { selected = min(max(0, index + step), curve.x.count - 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(yTitle).foregroundStyle(Theme.secondaryText)
            GeometryReader { proxy in
                graph
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case let .active(point) = phase { select(point.x, width: proxy.size.width) }
                    }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { select($0.location.x, width: proxy.size.width) })
            }
            Text(xTitle).foregroundStyle(Theme.secondaryText).frame(maxWidth: .infinity)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { legend }
                VStack(alignment: .leading, spacing: 6) { legend }
            }
            .monospacedDigit()
        }
        .font(Theme.Font.ui(13))
        .focusable()
        .focused($focused)
        .onAppear { focused = true }
        .background {
            HiddenKeyEquivalent(title: L("Characteristic Curve") + " ←", key: .leftArrow) { move(-1) }
            HiddenKeyEquivalent(title: L("Characteristic Curve") + " →", key: .rightArrow) { move(1) }
        }
        #if DEBUG && SPK_ENGINE && targetEnvironment(macCatalyst)
        .onChange(of: index, initial: true) { _, value in MacStockGridCheck.curveIndex = value }
        #endif
        .onKeyPress(.leftArrow) { move(-1); return .handled }
        .onKeyPress(.rightArrow) { move(1); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(xTitle + ", " + yTitle)
        .accessibilityValue(value)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(1)
            case .decrement: move(-1)
            @unknown default: break
            }
        }
    }

    @ViewBuilder private var legend: some View {
        Text(verbatim: String(format: "log₁₀ H %.4f", curve.x[index]))
        ForEach(channels, id: \.self) { i in
            HStack(spacing: 4) {
                Path { p in p.move(to: .zero); p.addLine(to: CGPoint(x: 20, y: 0)) }
                    .stroke(ink(i), style: style(i)).frame(width: 20, height: 1)
                Text(verbatim: read(i))
            }
        }
    }

    private func select(_ x: CGFloat, width: CGFloat) {
        let fraction = (x - 40) / max(1, width - 60)
        let value = curve.x[0] + fraction * (curve.x.last! - curve.x[0])
        selected = curve.x.indices.min { abs(curve.x[$0] - value) < abs(curve.x[$1] - value) }
    }

    private var graph: some View {
        Canvas { context, size in
            let values = curve.y.flatMap { $0 }.compactMap { $0 }
            let lo = floor((values.min() ?? 0) * 10) / 10
            let hi = max(lo + 0.1, ceil((values.max() ?? 1) * 10) / 10)
            let a = curve.x[0], b = curve.x.last!
            let w = max(1, size.width - 60), h = max(1, size.height - 36)
            func x(_ t: Double) -> Double { 40 + w * (t - a) / (b - a) }
            func y(_ d: Double) -> Double { 10 + h * (hi - d) / (hi - lo) }
            func line(_ p: CGPoint, _ q: CGPoint, _ opacity: Double) {
                var path = Path()
                path.move(to: p)
                path.addLine(to: q)
                context.stroke(path, with: .color(Theme.text.opacity(opacity)), lineWidth: 1)
            }
            func tick(_ value: Double, at point: CGPoint, anchor: UnitPoint) {
                let label = Text(verbatim: String(format: "%.2f", value)).font(Theme.Font.ui(11)).foregroundColor(Theme.secondaryText)
                context.draw(label, at: point, anchor: anchor)
            }
            for i in 0...5 {
                let d = lo + Double(i) * (hi - lo) / 5
                line(CGPoint(x: 40, y: y(d)), CGPoint(x: 40 + w, y: y(d)), 0.16)
                tick(d, at: CGPoint(x: 34, y: y(d)), anchor: .trailing)
            }
            let n = max(2, min(8, Int(w / 52)))
            for i in 0...n {
                let t = a + Double(i) * (b - a) / Double(n)
                line(CGPoint(x: x(t), y: 10), CGPoint(x: x(t), y: 10 + h), 0.16)
                tick(t, at: CGPoint(x: x(t), y: 16 + h), anchor: .top)
            }
            let cursor = x(curve.x[index])
            line(CGPoint(x: cursor, y: 10), CGPoint(x: cursor, y: 10 + h), 0.55)
            for i in channels {
                var trace = Path(), gap = true
                for j in curve.x.indices {
                    guard let d = curve.y[j][i] else { gap = true; continue }
                    let point = CGPoint(x: x(curve.x[j]), y: y(d))
                    if gap { trace.move(to: point) } else { trace.addLine(to: point) }
                    gap = false
                }
                context.stroke(trace, with: .color(ink(i)), style: style(i))
                if let d = curve.y[index][i] {
                    let dot = Path(ellipseIn: CGRect(x: cursor - 3, y: y(d) - 3, width: 6, height: 6))
                    context.fill(dot, with: .color(ink(i)))
                }
            }
        }
    }
}
