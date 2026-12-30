//  StockGridPanel.swift — the desktop's Film and Paper strips as grids (the owner, 2026-11-16, 2.4.1).
//
//  The request is quoted in `Services/StockPreviewGrid.swift`, which holds everything here that is a rule: the
//  order, the makers' groups, which cards wear the CINE pill, how many cards go across a width, and how the
//  column's room is divided. This file draws it, in the column's Film & Paper (`StockPreviewPanel(room:)`):
//
//  - **A strip is a grid that scrolls up and down** (`StockGrid`), its cards under their makers' names. A name
//    is held at the top of the strip while its cards scroll under it, so a strip one row tall still says whose
//    films it is showing. The column scrolls the whole panel as before; a wheel over a strip is the strip's.
//  - **A card is its picture and, under it, its name** (`StockGridCard`), as the library's tiles keep what is set
//    on a picture under it. The chosen card's ring is round the picture; a favourite's star is at the picture's top
//    right and a failed card's arrow on its left, as on the old card; **a cine stock wears the CINE pill at the
//    picture's top left**, in the accent; a paper the film recommends wears the film's dot before its name. A
//    greyed card (a paper that cannot print the film) is still and grey and keeps its menu.
//  - **Only the cards on screen are asked for**: the rows in the strip's window where it is scrolled to
//    (`StockGridLayout.shown`), so a strip scrolled past is not rendered.
//  - **A strip never rests looking broken** (the review of 2026-11-16; `StockGridLayout`): a card chosen where it
//    could not be seen is brought to its row's rest, straight under its maker's name, never to the middle; the
//    strip's foot is a rest too; and a row whose pictures are wholly under the held name is not drawn, so a card
//    goes under the name as one thing, its name with its picture. A card that is wholly seen is never moved
//    (`StockPreviewRules.reveal`'s rule: a tapped card never moves under the pointer).
//  - **A strip's grip is the line under its cards** (`StripSplitGrip`): dragged, it sizes the strip above it.
//  - **A column made wider or narrower re-lays the cards**: the chosen card is brought back into the strip's
//    window where the new rows took it out.

import SwiftUI
import UIKit

/// One strip as the desktop's grid: Develop's film cards, or its paper cards.
struct StockGrid: View {
    let session: OpenFrameSession
    let strip: StockStrip
    /// The strip's cards, its shelf's, in the strip's order (by maker, then by name).
    let cards: [StockPreviewCard]
    /// The stock chosen on this strip: the frame's film, or its paper.
    let selected: String
    /// The column's width, in the page's points: the cards across are its (`StockGridRule.columns`).
    let width: CGFloat
    /// "film" or "paper": the grid's accessibility identifier's tail.
    let name: String
    /// The slots of the cards on screen; the page that holds the grid asks for those.
    @Binding var visible: Set<String>
    let mode: StockPreviewMode
    let peek: StockPeek
    /// Whether a card is offered beyond what the strip can render (the film strip's shelf, for the papers).
    var serves: (StockPreviewCard) -> Bool = { _ in true }
    /// False with Apply Film Emulation off: every card is still and grey.
    var active = true
    /// False where the cards answer and show no picture (`StockCardButton.pictured`).
    var pictured = true
    /// **Each maker's All | Edge Print** (DESIGN 2.5.0 §17; the film grid's — the papers' has none): the makers whose
    /// header carries the control, those set to Edge Print (`cards` are already narrowed by them,
    /// `StockPreviewRules.edgeFiltered`), and the press.
    var edgeChoices: Set<String> = []
    var edgePrintOnly: Set<String> = []
    var setEdge: (String, StockEdgeFilter) -> Void = { _, _ in }

    /// Where the strip is scrolled to and how tall its window is, as they are now. Not view state: they change
    /// with every step of a scroll and draw nothing (what they draw is `shown`, which changes row by row).
    /// And the card last tapped in this strip: its choice is revealed as a tap's, any other as one made elsewhere.
    /// And the makers' choices the strip was last laid for: the one that changed is kept in front as its rows change.
    private final class Scrolled { var offset = 0.0; var window = 0.0; var tapped = ""; var printOnly: Set<String> = [] }
    @State private var scrolled = Scrolled()
    /// What the strip shows where it is: the maker's name held at its top, the rows not drawn, the rows asked for
    /// (`StockGridLayout.Shown`). Nil until the strip has told where it is: its top.
    @State private var shown: StockGridLayout.Shown?
    /// Where the strip is asked to scroll to (`StripScrolling`): the strip's open and a newly chosen card's reveal.
    @State private var ask: StripScrollAsk?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// A line of the grid, where `StockGridLayout` puts it: a maker's name, or a row of its cards (the row's place among
    /// the layout's rows).
    struct Placed: Identifiable, Equatable {
        enum Kind: Equatable { case brand(String), row(Int) }
        let kind: Kind
        /// Its top in the strip's content.
        let top: Double
        var id: String {
            switch kind {
            case .brand(let name): "brand:" + name
            case .row(let at): "row:\(at)"
            }
        }
    }

    /// The rows laid where the strip shows `now`: those drawn in its window, and as many again either side, so a step of
    /// a wheel or a trackpad finds the rows it brings in already laid.
    static func laid(_ now: StockGridLayout.Shown, layout: StockGridLayout, window: Double) -> Range<Int> {
        guard !layout.rows.isEmpty else { return 0..<0 }
        let reach = Int((window / max(layout.rowPitch, 1)).rounded(.up)) + 1
        let lo = max(0, min(now.rows.lowerBound, layout.rows.count) - reach)
        let hi = min(layout.rows.count, max(now.rows.upperBound, lo) + reach)
        return lo..<max(hi, lo)
    }

    /// The lines laid for `rows`: the rows, and each maker's name (`names`, in the layout's order) that stands over one
    /// of them or between two.
    static func placed(_ names: [String], layout: StockGridLayout, rows: Range<Int>) -> [Placed] {
        guard !rows.isEmpty else { return [] }
        let from = layout.rows[rows.lowerBound].top - StockGridRule.brandHeader - StockGridRule.gap - 0.5
        let to = layout.rows[rows.upperBound - 1].top + layout.rowHeight
        var lines: [Placed] = []
        for (i, top) in layout.names.enumerated() where i < names.count && top >= from && top <= to {
            lines.append(Placed(kind: .brand(names[i]), top: top))
        }
        for at in rows { lines.append(Placed(kind: .row(at), top: layout.rows[at].top)) }
        return lines
    }

    var body: some View {
        StockPerf.tally.gridBodies += 1
        let groups = StockPreviewRules.groups(cards)
        // The strip's papers once a grid, not once a card's question (`StockPreviewRow`: `paperCards` filters the
        // catalogue each time it is read).
        let papers = strip.paperCards
        let live: (StockPreviewCard) -> Bool = { [active, serves] card in
            active && (card.strip == .film || papers.contains(card)) && serves(card)
        }
        let across = mode == .automatic ? StockGridRule.columns(width: Double(width)) : 1
        let cell = mode == .automatic ? CGFloat(StockGridRule.cell(width: Double(width))) : max(1, width - CGFloat(2 * StockGridRule.margin))
        let layout = StockGridLayout(groups: groups.map { (headed: !$0.brand.isEmpty, count: $0.cards.count) }, width: Double(width), list: mode != .automatic)
        let named = groups.filter { !$0.brand.isEmpty }
        return GeometryReader { viewport in
            let window = Double(viewport.size.height)
            let now = shown ?? layout.shown(at: 0, window: window)
            ScrollView(.vertical) {
                // **Only the rows in the strip's window and a window either side are laid** (2.5.0, 2026-11-24): every
                // card was, in a plain stack, on "forty at the most" — 121 films are some 150 cards, and each grid's
                // update evaluated every one's face again (a walk of the film grid: 22,166 faces, `tools/stock_perf.py`).
                // Each line stands at the top `StockGridLayout` gives it, in a ground as tall as the rule's cards, so
                // the strip is exactly as tall inside as the rule says (what a grip's drag is held to) and every row is
                // where the rests say, however few are laid. A lazy stack was not used: it places what it has not laid
                // by an estimate, and a strip moved straight to a rest would land on rows it guessed.
                ZStack(alignment: .topLeading) {
                    Color.clear.frame(height: CGFloat(layout.content))
                    ForEach(Self.placed(named.map(\.brand), layout: layout, rows: Self.laid(now, layout: layout, window: window))) { line in
                        Group {
                            switch line.kind {
                            case .brand(let brand): header(brand)
                            case .row(let at):
                                // A card goes under the held name as one thing: a row whose pictures are wholly under
                                // it is not drawn, so its names never show without them (`StockGridLayout.Shown.gone`).
                                rowLine(layout.rows[at], cell: cell, live: live)
                                    .opacity(at < now.gone ? 0 : 1)
                                    .allowsHitTesting(at >= now.gone)
                            }
                        }
                        .offset(y: CGFloat(line.top))
                    }
                }
                .padding(.horizontal, CGFloat(StockGridRule.margin))
                // The room under the last card that lets the strip reach its foot: a row straight under the name.
                .padding(.bottom, CGFloat(layout.trailing(window: window)))
                .frame(maxWidth: .infinity, alignment: .leading)
                // Where the content is, before macOS 15 (`StripScrolling`).
                .modifier(StripOffsetReader())
                // A scroll over the strip is decided and moved by the app, the strip's or the column's, and left at a
                // row's rest (`MacWheelRow.swift`, round 4); its indicator is drawn at the panel's left edge there.
                .macScrollPassesToColumn(rests: { tall in
                    layout.rows.indices.map { min(layout.rest($0), layout.foot(window: tall)) } + [layout.foot(window: tall)]
                })
            }
            // The strip's indicator is at the panel's left (the owner, round 4): UIKit's on the right is not shown. On the
            // Mac this hides only UIKit's own indicator, not AppKit's scroller Catalyst draws: `StripIndicator` hides that.
            .scrollIndicators(.hidden)
            // Where the strip is, at every step of a scroll (kept, not drawn), and what it shows there as that changes:
            // a name held or pushed, a row gone under it, a row come in. Moved where it is asked to (`ask`).
            .modifier(StripScrolling(ask: ask, reduceMotion: reduceMotion, window: window,
                                     at: { offset, tall in
                                         if mode == .onDemand && abs(offset - scrolled.offset) > 0.1 { peek.cancel() }
                                         scrolled.window = tall
                                         scrolled.offset = offset
                                     },
                                     shownAt: { offset, tall in layout.shown(at: offset, window: tall) },
                                     shown: { next in show(next, layout: layout) }))
            .onAppear {
                scrolled.window = window
                scrolled.printOnly = edgePrintOnly
                rest(on: selected, layout: layout, window: window)
            }
            // The cards are others (another shelf's, another film's papers), or laid in other rows.
            .onChange(of: scenePhase) { _, phase in if phase != .active { peek.cancel() } }
            .onChange(of: layout) { _, next in
                peek.cancel()
                let tall = scrolled.window > 0 ? scrolled.window : window
                // A maker's All | Edge Print changed (DESIGN 2.5.0 §17): the makers above keep their rows, so its header
                // has not moved; where the strip was scrolled into its cards, it goes to that maker's rest.
                let changed = edgePrintOnly.symmetricDifference(scrolled.printOnly)
                scrolled.printOnly = edgePrintOnly
                if changed.count == 1, let brand = changed.first {
                    if let i = named.firstIndex(where: { $0.brand == brand }), i < next.names.count {
                        let rest = min(i == 0 && !next.rows.isEmpty && next.rows[0].headed ? 0 : next.names[i], next.foot(window: tall))
                        if scrolled.offset > rest + 0.5 {
                            scrolled.offset = rest
                            ask = StripScrollAsk(y: rest, animated: false, serial: (ask?.serial ?? 0) + 1)
                        }
                    }
                }
                show(next.shown(at: scrolled.offset, window: tall), layout: next)
            }
            .onChange(of: viewport.size.height) { _, tall in
                show(layout.shown(at: scrolled.offset, window: Double(tall)), layout: layout)
            }
            // Decided after the update's layout, so a paper grid just laid out for a new film is where it now is
            // (`StripScroller`).
            .onChange(of: selected) { _, id in
                DispatchQueue.main.async { reveal(id, layout: layout, window: window) }
            }
            // More or fewer cards across: the rows are others, and the chosen card may have left the window.
            .onChange(of: across) { _, _ in
                DispatchQueue.main.async { reveal(selected, layout: layout, window: window) }
            }
            // The maker's name held at the top while its cards scroll under it, pushed out by the next one. Its
            // ground covers the strip from its top to the name's foot: what scrolls under it is cut there. **It takes
            // the click there** (round 4, the owner's "the status bar overlap … is creating some overlap issues"): a
            // card under the name is not chosen through it, and a card's visible part under the name is the card's. A
            // scroll over it is still the strip's (`MacNestedScrolls` decides by the strip's place, not the hit view).
            .overlay(alignment: .top) {
                if let held = now.held, held < named.count {
                    header(named[held].brand).padding(.horizontal, CGFloat(StockGridRule.margin))
                        .background(Theme.background)
                        .contentShape(Rectangle())
                        .onTapGesture {}
                        .offset(y: CGFloat(now.push)).accessibilityHidden(true)
                }
            }
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("v5.develop.grid." + name)
    }

    /// What the strip shows where it now is: drawn (the held name, the rows gone under it), and its cards asked for.
    private func show(_ next: StockGridLayout.Shown, layout: StockGridLayout) {
        if shown != next { shown = next }
        guard mode == .automatic else { return }
        let asked = Set(next.rows.flatMap { layout.rows[$0].cards }.filter { $0 < cards.count }.map { cards[$0].slot })
        let mine = Set(cards.map(\.slot))
        let kept = visible.subtracting(mine).union(asked)
        if kept != visible { visible = kept }
    }

    private func row(of id: String, in layout: StockGridLayout) -> Int? {
        cards.firstIndex { $0.stock == id }.flatMap(layout.row(ofCard:))
    }

    /// The strip as it opens: the chosen card's row at rest, straight under its maker's name.
    private func rest(on id: String, layout: StockGridLayout, window: Double) {
        let to = row(of: id, in: layout).map { min(layout.rest($0), layout.foot(window: window)) } ?? 0
        scrolled.offset = to
        ask = StripScrollAsk(y: to, animated: false, serial: (ask?.serial ?? 0) + 1)
        show(layout.shown(at: to, window: window), layout: layout)
    }

    /// A newly chosen card (`StockGridLayout.reveal`): left where it is when it is wholly seen; brought the least
    /// way up when it was tapped and only the strip's foot cuts it; otherwise to its rest — straight under its
    /// maker's name, no row cut above it.
    private func reveal(_ id: String, layout: StockGridLayout, window: Double) {
        guard let row = row(of: id, in: layout) else { return }
        let tapped = scrolled.tapped == id
        scrolled.tapped = ""
        let to = layout.reveal(row: row, from: scrolled.offset, window: scrolled.window > 0 ? scrolled.window : window, tapped: tapped)
        guard abs(to - scrolled.offset) > 0.5 else { return }
        ask = StripScrollAsk(y: to, animated: true, serial: (ask?.serial ?? 0) + 1)
    }

    /// A maker's header, with its All | Edge Print where the maker has films of both kinds.
    private func header(_ brand: String) -> StockBrandHeader {
        StockBrandHeader(name: brand, grid: name,
                         filter: edgeChoices.contains(brand) ? (edgePrintOnly.contains(brand) ? .print : .all) : nil,
                         set: { filter in setEdge(brand, filter) })
    }

    /// A row of cards, each as wide as the rule's card.
    private func rowLine(_ row: StockGridLayout.Row, cell: CGFloat, live: @escaping (StockPreviewCard) -> Bool) -> some View {
        HStack(alignment: .top, spacing: CGFloat(StockGridRule.gap)) {
            ForEach(cards[row.cards.clamped(to: 0..<cards.count)], id: \.stock) { card in
                if mode == .automatic {
                    self.cell(card, live: live(card)).frame(width: cell)
                } else {
                    StockListRow(session: session, strip: strip, card: card, selected: card.stock == selected,
                                 live: live(card), previews: pictured && mode == .onDemand, peek: peek,
                                 tapped: { scrolled.tapped = card.stock })
                        .frame(width: cell).id(card.id)
                }
            }
        }
    }

    /// One card's button. Its own function, as `StockPreviewRow`'s is (Xcode 26's type checker, 2026-11-08).
    private func cell(_ card: StockPreviewCard, live: Bool) -> some View {
        let chosen = card.stock == selected
        return StockCardButton(session: session, strip: strip, card: card, selected: chosen, live: live, pictured: pictured,
                               tapped: { scrolled.tapped = card.stock }) { state, starred in
            StockGridCard(card: card, state: state, starred: starred, selected: chosen, live: live,
                          imageHeight: CGFloat(StockGridRule.imageHeight(width: Double(width))))
        }
    }
}

/// One dwell per panel. Removing the old target before the delay releases its job
/// immediately. The previous row may receive its exit after the new row's entry.
@MainActor @Observable
final class StockPeek {
    #if DEBUG
    static weak var mounted: StockPeek?
    #endif
    private(set) var target: StockPreviewCard?
    @ObservationIgnored private var pending: StockPreviewCard?
    @ObservationIgnored private var dwell: Task<Void, Never>?

    func request(_ card: StockPreviewCard, immediately: Bool) {
        cancel()
        pending = card
        if immediately { target = card; return }
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard !Task.isCancelled, let self, self.pending == card else { return }
            self.target = card
        }
    }

    func cancel(_ card: StockPreviewCard? = nil) {
        guard card == nil || card == pending else { return }
        dwell?.cancel()
        dwell = nil
        pending = nil
        target = nil
    }
}

private struct StockListRow: View {
    let session: OpenFrameSession
    let strip: StockStrip
    let card: StockPreviewCard
    let selected: Bool
    let live: Bool
    let previews: Bool
    let peek: StockPeek
    let tapped: () -> Void
    @FocusState private var focused: Bool
    @State private var hovered = false

    var body: some View {
        let showing = previews && live && peek.target == card
        StockCardButton(session: session, strip: strip, card: card, selected: selected, live: live,
                        pictured: showing, tapped: { peek.cancel(); tapped() }) { state, starred in
            HStack(spacing: 6) {
                Image(systemName: "checkmark").opacity(selected ? 1 : 0).frame(width: 12)
                if card.strip == .paper, StockCatalog.shared.isRecommendedPairing(film: card.film, paper: card.stock) {
                    Circle().fill(StockCatalog.shared.stock(card.film)?.color ?? Theme.text).frame(width: 6, height: 6)
                }
                Text(focused ? (StockCatalog.shared.stock(card.stock)?.name ?? card.shownName) : card.shownName)
                    .lineLimit(2).minimumScaleFactor(11.0 / 12)
                Spacer(minLength: 0)
                if StockPreviewRules.wearsCinePill(card) { CinePill() }
                if starred { Image(systemName: "star.fill").foregroundStyle(Theme.accent) }
                if state == .failed { Image(systemName: "arrow.clockwise") }
            }
            .font(Theme.Font.ui(12, selected ? .semibold : .medium))
            .foregroundStyle(selected ? Theme.text : Theme.secondaryText)
            .padding(.horizontal, 7)
            .frame(height: CGFloat(StockGridLayout.listHeight))
            .background(hovered || focused ? Theme.card : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Theme.selectionFrame : .clear) }
            .opacity(live ? 1 : Theme.disabledOpacity)
            .contentShape(Rectangle())
            .background {
                if showing, let image = state?.image {
                    StockPreviewAnchor(image: image).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .focused($focused)
        .onHover { inside in
            hovered = inside
            if inside && previews && live { peek.request(card, immediately: false) }
            else { peek.cancel(card) }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in peek.cancel(card) }
        .onChange(of: focused) { _, on in
            if on && previews && live { peek.request(card, immediately: true) }
            else { peek.cancel(card) }
        }
        .onChange(of: live && previews) { _, on in if !on { peek.cancel(card) } }
        .onDisappear { peek.cancel(card) }
    }
}

/// The strip and its enclosing inspector both clip. Place the picture beside the
/// row in its own window's coordinates, without taking a click or keyboard focus.
private struct StockPreviewAnchor: UIViewRepresentable {
    let image: UIImage
    final class Anchor: UIView {
        let picture = UIImageView()
        override func didMoveToWindow() {
            super.didMoveToWindow()
            picture.removeFromSuperview()
            guard let window else { return }
            window.addSubview(picture)
            place()
        }

        override func layoutSubviews() { super.layoutSubviews(); place() }

        func place() {
            guard let window else { return }
            let row = convert(bounds, to: window)
            let area = window.bounds.inset(by: window.safeAreaInsets).insetBy(dx: 10, dy: 10)
            let size = min(200, max(0, max(area.maxX - row.maxX, row.minX - area.minX) - 14), max(0, area.height))
            let x = row.maxX + 14 + size <= area.maxX ? row.maxX + 14 : row.minX - 14 - size
            let y = min(max(area.minY, row.midY - size / 2), area.maxY - size)
            picture.frame = CGRect(x: x, y: y, width: size, height: size)
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.isUserInteractionEnabled = false
        anchor.picture.accessibilityIdentifier = "stock.peek"
        anchor.picture.isUserInteractionEnabled = false
        anchor.picture.accessibilityElementsHidden = true
        anchor.picture.contentMode = .scaleAspectFit
        anchor.picture.backgroundColor = .secondarySystemBackground
        anchor.picture.layer.cornerRadius = 8
        anchor.picture.clipsToBounds = true
        return anchor
    }

    func updateUIView(_ view: Anchor, context: Context) { view.picture.image = image; view.place() }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.picture.removeFromSuperview() }
}

/// A maker's name over its cards: small capitals and a hairline to the strip's edge. It stays at the strip's top
/// while its cards scroll under it, so it is drawn on the column's ground.
///
/// **All | Edge Print** at its trailing end, where the maker has films of both kinds (DESIGN 2.5.0 §17; `filter` nil:
/// none): a two-way 18 high in the header's 22, a `Theme.card` capsule with the white capsule on the side in force.
struct StockBrandHeader: View {
    let name: String
    /// "film" or "paper": the control's identifier's stem.
    var grid = "film"
    var filter: StockEdgeFilter? = nil
    var set: (StockEdgeFilter) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 8) {
            Text(name.uppercased()).font(Theme.Font.ui(10, .semibold)).tracking(0.8)
                .foregroundStyle(Theme.secondaryText).lineLimit(1).fixedSize()
                .accessibilityLabel(name)
                .accessibilityAddTraits(.isHeader)
            Rectangle().fill(Theme.rule).frame(height: 0.5).accessibilityHidden(true)
            if let filter { edgeSwitch(filter) }
        }
        .frame(height: CGFloat(StockGridRule.brandHeader))
        // Past the cards' edges by the ring's width, so a chosen card's ring is covered with its card.
        .padding(.horizontal, 3)
        .background(Theme.background)
        .padding(.horizontal, -3)
        .accessibilityElement(children: .contain)
    }

    private func edgeSwitch(_ now: StockEdgeFilter) -> some View {
        HStack(spacing: 0) {
            ForEach(StockEdgeFilter.allCases, id: \.self) { side in
                let on = side == now
                let says = side == .all ? L("All films") : L("Films with an edge print")
                Button { if !on { set(side) } } label: {
                    Text(side == .all ? L("All") : L("Edge Print", as: "a film filter"))
                        .font(Theme.Font.ui(11.5, on ? .semibold : .medium))
                        .foregroundStyle(on ? Theme.onSelection : Theme.secondaryText)
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, 8)
                        .frame(height: 18)
                        .background { if on { Capsule().fill(Theme.selection).padding(1) } }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(says)
                .accessibilityLabel(says)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("v5.develop.grid.\(grid).edge.\(name).\(side.rawValue)")
            }
        }
        .background(Theme.card, in: Capsule())
    }
}

/// A card of the desktop's grid: the picture, and its name under it.
struct StockGridCard: View {
    let card: StockPreviewCard
    /// What the card shows; nil while it is greyed.
    let state: StockPreviewState?
    let starred: Bool
    let selected: Bool
    let live: Bool
    let imageHeight: CGFloat

    private static let radius: CGFloat = 6

    var body: some View {
        VStack(spacing: CGFloat(StockGridRule.captionGap)) {
            picture
            caption
        }
        .contentShape(Rectangle())
    }

    private var catalog: StockCatalog { .shared }

    private var picture: some View {
        Rectangle().fill(catalog.stock(card.stock)?.color ?? Theme.card)
            .frame(maxWidth: .infinity).frame(height: imageHeight)
            .overlay { if let image = state?.image { Image(uiImage: image).resizable().scaledToFill() } }
            .overlay { if state?.isRendering == true { ProgressView().tint(.white).scaleEffect(0.6) } }
            .overlay(alignment: .topLeading) {
                if StockPreviewRules.wearsCinePill(card) {
                    CinePill().background(Capsule().fill(Color.black.opacity(0.5))).padding(4)
                }
            }
            // The picture's top right holds a failed card's arrow and a favourite's star, the arrow on the star's left.
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 3) {
                    if state == .failed { Image(systemName: "arrow.clockwise").font(.system(size: 9)).foregroundStyle(.white) }
                    if starred { StockStar() }
                }
                .padding(4)
            }
            .clipShape(RoundedRectangle(cornerRadius: Self.radius))
            .overlay { RoundedRectangle(cornerRadius: Self.radius).stroke(selected ? Theme.selectionFrame : .clear, lineWidth: 2) }
            .saturation(live ? 1 : 0)
            .opacity(live ? 1 : Theme.disabledOpacity)
    }

    /// The name, two lines at the most, and before it the film's dot on the paper the film recommends.
    private var caption: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            if card.strip == .paper, catalog.isRecommendedPairing(film: card.film, paper: card.stock) {
                Circle().fill(catalog.stock(card.film)?.color ?? .white).frame(width: 5, height: 5)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
            }
            Text(card.shownName)
                .font(Theme.Font.ui(10, selected ? .semibold : .medium))
                .foregroundStyle(selected ? Theme.text : Theme.secondaryText)
                .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .frame(height: CGFloat(StockGridRule.caption), alignment: .top)
        .opacity(live ? 1 : Theme.disabledOpacity)
    }
}

/// The line under a strip's cards, dragged up and down: 9 pt tall, a short bar in its middle that lights under the
/// pointer (with the Mac's resize cursor) and while it is dragged. VoiceOver adjusts it in steps of 24 pt.
///
/// **Round 4 (the owner's third hand test, 2026-11-16: "the split line … is not really draggable")**: round 3's grip was
/// SwiftUI's `dragBesideScroll` recogniser in the column's scroll view, read in the grip's own points while the grip
/// moved with the height it dragged. Under a mouse's press and drag posted into the app (`MacStockGridHandCheck`) it
/// never moved the strip, at 100 %, 150 % and 80 % alike, while its hover and cursor worked. So the pointer is UIKit's
/// own here (`GripPointerView`, `MaskPress`: recognised at the press, never prevented by the column's recognisers):
/// **the drag is read in the window's points from where it was pressed**, and the travel turned into the grip's own
/// points by how large the window draws it (the interface scale), so the strip's foot follows the pointer 1:1 whatever
/// the scale and however the grip has moved since. `moved(start, travel)`: the height when the press began and the
/// travel since, in the page's points. Its reach is 6 pt past the line on each side, over the strip's foot and the
/// next header (`reach`), so a press near the line takes it.
struct StripSplitGrip: View {
    let label: String
    let value: Double
    let began: () -> Void
    let moved: (Double, Double) -> Void
    let ended: () -> Void

    static let height: CGFloat = 9
    /// How far past the line, up and down, a press still takes the grip.
    static let reach: CGFloat = 6

    @State private var dragging = false
    @State private var hot = false

    var body: some View {
        Color.clear
            .frame(height: Self.height)
            .overlay {
                Capsule().fill(hot || dragging ? Theme.dim : Theme.rule)
                    .frame(width: 36, height: 3)
                    .allowsHitTesting(false)
            }
            .overlay {
                GripPointer(value: value,
                            hovered: { hot = $0 },
                            began: { dragging = true; began() },
                            moved: moved,
                            ended: { dragging = false; ended() })
                    .padding(.vertical, -Self.reach)
            }
            .help(L("Drag to resize"))
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityValue(String(Int(value)))
            .accessibilityAdjustableAction { direction in
                began()
                switch direction {
                case .increment: moved(value, 24)
                case .decrement: moved(value, -24)
                @unknown default: break
                }
                ended()
            }
    }
}

/// The grip's pointer in UIKit: the hover (the resize cursor, set again at every move since UIKit sets its own), and
/// the press and its drag in the window's points (`StripSplitGrip`).
private struct GripPointer: UIViewRepresentable {
    var value: Double
    var hovered: (Bool) -> Void
    var began: () -> Void
    var moved: (Double, Double) -> Void
    var ended: () -> Void

    func makeUIView(context: Context) -> GripPointerView { GripPointerView() }
    func updateUIView(_ v: GripPointerView, context: Context) {
        v.value = value; v.hovered = hovered; v.began = began; v.moved = moved; v.ended = ended
    }
}

final class GripPointerView: UIView {
    var value = 0.0
    var hovered: (Bool) -> Void = { _ in }
    var began: () -> Void = {}
    var moved: (Double, Double) -> Void = { _, _ in }
    var ended: () -> Void = {}
    /// The press: the height then, and the pointer's place in the window then.
    private var press: (height: Double, y: CGFloat)?
    private var draggedYet = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        accessibilityIdentifier = "v5.develop.grip.pointer"
        isAccessibilityElement = false
        addGestureRecognizer(MaskPress(target: self, action: #selector(pressed(_:))))
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovering(_:)))
        addGestureRecognizer(hover)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The press decided at its own point (`PressPoint`): the pointer's area hit-test would otherwise give a press on
    /// this thin line to the cards and the header round it.
    private var pressPoint = PressPoint()
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard bounds.insetBy(dx: -pressPoint.reach, dy: -pressPoint.reach).contains(point) else { return false }
        return pressPoint.inside(point, with: event) { [unowned self] p in bounds.contains(p) }
    }

    /// How many of the window's points one of this view's is drawn at: the interface scale's.
    private var drawn: CGFloat {
        guard let window else { return 1 }
        return convert(bounds, to: window).height / max(bounds.height, 1)
    }

    #if DEBUG
    /// The last hover a grip saw (`MacStockGridHandCheck`): true while the pointer is over it.
    nonisolated(unsafe) static var lastHover: Bool?
    #endif

    @objc private func hovering(_ g: UIHoverGestureRecognizer) {
        #if DEBUG
        Self.lastHover = g.state == .began || g.state == .changed
        #endif
        switch g.state {
        case .began, .changed: hovered(true); MacCursor.resize(sideways: false)
        default: hovered(false); if press == nil { MacCursor.arrow() }
        }
    }

    @objc private func pressed(_ g: MaskPress) {
        guard let window else { return }
        let y = g.location(in: window).y
        switch g.state {
        case .began:
            press = (value, y)
            draggedYet = false
            MacCursor.resize(sideways: false)
        case .changed:
            _ = g.take()
            guard let press else { return }
            let travel = (y - press.y) / max(drawn, 0.01)
            // A press that does not move is not a drag: nothing is sized, nothing kept at its lift.
            guard draggedYet || abs(travel) >= 1 else { return }
            if !draggedYet { draggedYet = true; began() }
            moved(press.height, Double(travel))
            MacCursor.resize(sideways: false)
        default:
            _ = g.take()
            if let press, draggedYet {
                moved(press.height, Double((y - press.y) / max(drawn, 0.01)))
                ended()
            }
            press = nil
            draggedYet = false
        }
    }
}

// MARK: the strip's scroll, by system (2.4.2: macOS 14)

/// A place the strip is asked to scroll to: `serial` makes the same place asked again a new ask.
struct StripScrollAsk: Equatable {
    var y: Double
    var animated: Bool
    var serial: Int
}

/// The coordinate space the strip's content is measured in where the system cannot say where a scroll is (before macOS 15).
private let stripScrollSpace = "stock.strip.scroll"

private struct StripOffsetKey: PreferenceKey {
    static let defaultValue = 0.0
    static func reduce(value: inout Double, nextValue: () -> Double) { value = nextValue() }
}

/// The strip's scroll as the panel reads and moves it. On macOS 15 and later (Mac Catalyst 18), the system's own:
/// `ScrollPosition` and `onScrollGeometryChange`, as the strip has always been. On macOS 14 the scroll is read from where
/// its content is (`StripOffsetReader`, a preference in a named space), so the held maker's name, the rows under it and the
/// cards' pictures follow the scroll as they do on 15; the strip is not moved for the app there (no API before 15 moves a
/// scroll view to a point), so it opens at its top and a chosen card is not brought into view.
struct StripScrolling: ViewModifier {
    let ask: StripScrollAsk?
    let reduceMotion: Bool
    let window: Double
    let at: (_ offset: Double, _ window: Double) -> Void
    let shownAt: (_ offset: Double, _ window: Double) -> StockGridLayout.Shown
    let shown: (StockGridLayout.Shown) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(StripScrollingSystem(ask: ask, reduceMotion: reduceMotion, at: at, shownAt: shownAt, shown: shown))
        } else {
            content
                .coordinateSpace(name: stripScrollSpace)
                .onPreferenceChange(StripOffsetKey.self) { offset in
                    at(offset, window)
                    shown(shownAt(offset, window))
                }
        }
    }
}

/// What the strip's content tells of where it is, before macOS 15 (`StripScrolling`); nothing on 15 and later.
struct StripOffsetReader: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
        } else {
            content.background(GeometryReader { g in
                Color.clear.preference(key: StripOffsetKey.self, value: Double(-g.frame(in: .named(stripScrollSpace)).minY))
            })
        }
    }
}

@available(iOS 18.0, *)
private struct StripScrollingSystem: ViewModifier {
    let ask: StripScrollAsk?
    let reduceMotion: Bool
    let at: (Double, Double) -> Void
    let shownAt: (Double, Double) -> StockGridLayout.Shown
    let shown: (StockGridLayout.Shown) -> Void
    @State private var position = ScrollPosition(y: 0)
    @State private var done = 0

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGPoint.self) { CGPoint(x: $0.containerSize.height, y: $0.contentOffset.y) } action: { _, p in
                at(Double(p.y), Double(p.x))
            }
            .onScrollGeometryChange(for: StockGridLayout.Shown.self) { shownAt(Double($0.contentOffset.y), Double($0.containerSize.height)) } action: { _, next in
                shown(next)
            }
            .onAppear { move(ask) }
            .onChange(of: ask) { _, next in move(next) }
    }

    /// The ask, once: the strip's open at once, a reveal eased (as before 2.4.2).
    private func move(_ ask: StripScrollAsk?) {
        guard let ask, ask.serial != done else { return }
        done = ask.serial
        if ask.animated {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { position.scrollTo(y: CGFloat(ask.y)) }
        } else {
            position.scrollTo(y: CGFloat(ask.y))
        }
    }
}
