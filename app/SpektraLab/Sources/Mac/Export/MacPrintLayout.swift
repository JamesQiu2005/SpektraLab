//  MacPrintLayout.swift — Print Layout, the Export page's second mode (DESIGN 2.5.0 §8.2): the column's rows and the
//  sheet the preview draws.
//
//  The page (`MacExportPage`) keeps its shape: the controls in the left column, the preview at the right, the chosen
//  pictures beside it when there are several. With its switch on **Print Layout** the column holds the sheet's rows —
//  Print recipe, Paper, Orientation, Margins, Photo border, Placement, Position, Resolution — and then the File page's
//  own Format (JPEG and TIFF), Quality, Colour, Naming and Save to; the preview is the sheet.
//
//  **The preview draws the plan** (`PrintSheetPlan`, the one the writer composes): the sheet's rectangle and the
//  picture's, each the plan's pixels times one scale. It has no arithmetic of its own, so what it shows is what the
//  file is (`MacPrintLayoutCheck` reads both back).
//
//  Nothing here changes the open frame: the page's pictures are the ones it was opened with (trap 34).

import SwiftUI

/// The Export page's two modes.
enum MacExportMode: String, CaseIterable, Hashable {
    case file, printLayout
    var title: String {
        switch self {
        case .file: L("File", as: "the Export page's mode")
        case .printLayout: L("Print Layout")
        }
    }
}

/// A print sheet's format: JPEG or TIFF (the first milestone's). A recipe of another keeps it for File; a sheet is
/// written in the nearest of the two: HEIF as JPEG, PNG (lossless) as TIFF.
extension ExportRecipe {
    var sheetFormat: Format { format == .tiff || format == .png ? .tiff : .jpeg }
    /// The recipe a sheet is written with: its format the sheet's.
    var forSheet: ExportRecipe {
        var r = self
        r.format = sheetFormat
        return r
    }
}

// MARK: - the column

/// The Print Layout rows of the export column, from the print recipes to the resolution.
struct MacPrintLayoutRows: View {
    @Binding var layout: PrintLayout
    /// The print recipe the page works from; nil once the layout is no recipe's.
    @Binding var recipeID: PrintRecipe.ID?
    @Environment(AppServices.self) private var model
    @State private var naming: Naming?
    @State private var name = ""

    private enum Naming: Equatable { case new, rename(PrintRecipe.ID) }
    private var store: PrintRecipeStore { model.printRecipes }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(L("Print recipe")).padding(.horizontal, 20).padding(.top, 6)
            chips.padding(.top, 10)
            if let problem = store.problem {
                Text(problem).font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.top, 8)
            }
            GroupBox(radius: 14) {
                paperRow.modifier(PrintSeparated())
                if layout.paper == .custom { customRow.modifier(PrintSeparated()) }
                ExportRow(label: L("Orientation"), height: 46) {
                    MacGlyphSwitch(options: PrintLayout.Orientation.allCases, selection: $layout.orientation, id: "print.orientation") { o in
                        switch o {
                        case .auto: (L("Auto", as: "a sheet's orientation"), nil)
                        case .portrait: (L("Portrait"), "rectangle.portrait")
                        case .landscape: (L("Landscape"), "rectangle")
                        }
                    }
                }
                .modifier(PrintSeparated())
                marginsRow.modifier(PrintSeparated())
                borderRow.modifier(PrintSeparated())
                ExportRow(label: L("Placement", as: "a picture on a sheet"), height: 46) {
                    SegmentedSwitch(options: PrintLayout.Placement.allCases, selection: $layout.placement,
                                    title: { $0 == .fit ? L("Fit", as: "a picture on a sheet") : L("Fill", as: "a picture on a sheet") },
                                    segmentWidth: 64)
                        .accessibilityIdentifier("print.placement")
                }
                .modifier(PrintSeparated())
                positionRow.modifier(PrintSeparated())
                resolutionRow
            }
            .padding(.horizontal, Theme.Metric.margin)
            .padding(.top, 14)
        }
        .alert(naming == .new ? L("New Print Recipe") : L("Rename Print Recipe"),
               isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField(layout.paper.title, text: $name).textInputAutocapitalization(.words)
            Button(L("Cancel"), role: .cancel) { naming = nil }
            Button(L("Save")) { commitName() }
        } message: {
            Text(naming == .new ? L("Saves this layout under a name: the paper, margins, border, placement and PPI.") : L("A new name for this print recipe."))
        }
    }

    // MARK: the recipes

    private var chips: some View {
        ChipFlow(spacing: 8, lineSpacing: 8) {
            ForEach(store.recipes) { saved in
                PrintChip(title: saved.shownName, on: saved.id == lit?.id) {
                    withAnimation(.easeOut(duration: 0.15)) { layout = saved.layout; recipeID = saved.id }
                }
                .contextMenu { menu(saved) }
                .accessibilityIdentifier("print.recipe")
            }
            PrintChip(title: L("＋ New"), on: false) { name = ""; naming = .new }
                .accessibilityLabel(L("New print recipe"))
                .accessibilityIdentifier("print.recipe.new")
                .disabled(!store.canWrite)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Metric.margin)
    }

    /// The chip lit: the recipe the page works from while its layout is unchanged, else any whose layout this is.
    private var lit: PrintRecipe? { store.saved(as: layout, id: recipeID) }

    @ViewBuilder private func menu(_ saved: PrintRecipe) -> some View {
        if saved.id == recipeID, saved.layout.held != layout.held {
            Button(L("Update to This Layout")) { store.update(saved.id, with: layout) }
        }
        Button(L("Rename…")) { name = saved.name; naming = .rename(saved.id) }
        Button(L("Delete"), role: .destructive) {
            if store.remove(saved.id), recipeID == saved.id { recipeID = nil }
        }
        .disabled(!store.canRemove)
    }

    private func commitName() {
        switch naming {
        case .new: if let made = store.add(layout, named: name.isEmpty ? layout.paper.title : name) { recipeID = made.id }
        case .rename(let id): store.rename(id, to: name)
        case nil: break
        }
        naming = nil
    }

    // MARK: rows

    private var paperRow: some View {
        Menu {
            ForEach(PrintLayout.Paper.allCases, id: \.self) { p in
                Button { layout.paper = p } label: {
                    if p == layout.paper { Label(p.title, systemImage: "checkmark") } else { Text(p.title) }
                }
            }
        } label: {
            DrawnBand(height: 46) {
                DrawnText(L("Paper", as: "a sheet's size"), 14, .semibold).leading(14).baseline(29)
                DrawnText(layout.paper.title, 14, .medium, Theme.secondaryText).trailingInset(30).baseline(29)
                Chevron().trailingInset(19).centreY(24)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(PressStyle(scale: 1))
        .menuIndicator(.hidden)
        .accessibilityLabel(L("Paper, \(layout.paper.title)"))
        .accessibilityIdentifier("print.paper")
    }

    /// Custom's two measures, in the unit chosen under Margins.
    private var customRow: some View {
        HStack(spacing: 8) {
            Text(L("Size", as: "a custom paper")).font(Theme.Font.ui(14, .semibold)).foregroundStyle(Theme.text).fixedSize()
            Spacer(minLength: 6)
            measure($layout.customWidthMM, range: PrintMeasure.mmRange, label: L("Paper width"), id: "print.custom.width")
            Text(verbatim: "×").font(Theme.Font.ui(13)).foregroundStyle(Theme.dim)
            measure($layout.customHeightMM, range: PrintMeasure.mmRange, label: L("Paper height"), id: "print.custom.height")
            Text(layout.unit.title).font(Theme.Font.ui(13, .medium)).foregroundStyle(Theme.dim).fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
    }

    /// Margins: top, left, bottom, right, the unit and the link that holds them equal.
    private var marginsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L("Margins")).font(Theme.Font.ui(14, .semibold)).foregroundStyle(Theme.text).fixedSize()
                Spacer(minLength: 6)
                side(L("T", as: "the top margin"), \.top, L("Top margin"), "print.margin.top")
                side(L("L", as: "the left margin"), \.left, L("Left margin"), "print.margin.left")
                unitMenu
            }
            HStack(spacing: 8) {
                Spacer(minLength: 6)
                side(L("B", as: "the bottom margin"), \.bottom, L("Bottom margin"), "print.margin.bottom")
                side(L("R", as: "the right margin"), \.right, L("Right margin"), "print.margin.right")
                Button {
                    layout.linked.toggle()
                    if layout.linked { layout.margins = .init(all: layout.margins.top) }
                } label: {
                    Image(systemName: layout.linked ? "link" : "link.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(layout.linked ? Theme.accent : Theme.dim)
                        .frame(width: 34, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Keep the four margins equal"))
                .accessibilityAddTraits(layout.linked ? .isSelected : [])
                .accessibilityIdentifier("print.margins.link")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private func side(_ letter: String, _ key: WritableKeyPath<PrintLayout.Margins, Double>, _ label: String, _ id: String) -> some View {
        HStack(spacing: 4) {
            Text(letter).font(Theme.Font.ui(12, .semibold)).foregroundStyle(Theme.dim).fixedSize()
            measure(Binding(get: { layout.margins[keyPath: key] }, set: { v in
                if layout.linked { layout.margins = .init(all: v) } else { layout.margins[keyPath: key] = v }
            }), range: PrintLayout.marginRange, label: label, id: id)
        }
    }

    /// A measure's field, in the layout's unit; kept in millimetres.
    private func measure(_ mm: Binding<Double>, range: ClosedRange<Double>, label: String, id: String) -> some View {
        let unit = layout.unit
        // A comma is a decimal point, as on the Size page ("25,4" is 25.4, not 254: `PrintMeasure.decimal`).
        return SliderField(shown: unit.text(mm.wrappedValue), width: 52, parse: PrintMeasure.decimal,
                           commit: { v in mm.wrappedValue = (v * unit.millimetres).clamped(to: range) })
            .accessibilityLabel(label + ", " + unit.title)
            .accessibilityIdentifier(id)
    }

    private var unitMenu: some View {
        Menu {
            ForEach(PrintLayout.Unit.allCases, id: \.self) { u in
                Button { layout.unit = u } label: {
                    if u == layout.unit { Label(u.title, systemImage: "checkmark") } else { Text(u.title) }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Text(layout.unit.title).font(Theme.Font.ui(13, .medium)).foregroundStyle(Theme.text).lineLimit(1).fixedSize()
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.dim)
            }
            .padding(.horizontal, 7)
            .frame(minWidth: 48)
            .frame(height: 30)
            .fixedSize()
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(PressStyle(scale: 1))
        .menuIndicator(.hidden)
        .accessibilityLabel(L("Unit, \(layout.unit.title)"))
        .accessibilityIdentifier("print.unit")
    }

    /// Photo border: white round the picture, inside the cell; 0 to 50 mm.
    private var borderRow: some View {
        ValueSlider(title: L("Photo border"), value: $layout.borderMM, range: PrintLayout.borderRange, rest: 0, step: 0.5,
                    text: { L("\(PrintLayout.Unit.mm.text($0)) mm") }, showsRest: false, labelWidth: 96, fieldWidth: 64)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .accessibilityIdentifier("print.border")
    }

    private var positionRow: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Position")).font(Theme.Font.ui(14, .semibold)).foregroundStyle(Theme.text)
                Text(layout.placement == .fit ? L("Where the picture stands") : L("Which part is kept"))
                    .font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            MacPositionPicker(position: $layout.position)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var resolutionRow: some View {
        HStack(spacing: 8) {
            Text(L("Resolution")).font(Theme.Font.ui(14, .semibold)).foregroundStyle(Theme.text).fixedSize()
            Spacer(minLength: 6)
            SliderField(shown: "\(layout.ppi)", width: 58, parse: SliderField.number(from:),
                        commit: { v in layout.ppi = PrintMeasure.whole(v, in: PrintMeasure.ppiRange) })
                .accessibilityLabel(L("Resolution, in pixels an inch"))
                .accessibilityIdentifier("print.ppi")
            Text(verbatim: "PPI").font(Theme.Font.ui(13, .medium)).foregroundStyle(Theme.dim)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
    }
}

/// The File page's own rows that a sheet takes too: Format (JPEG and TIFF), Quality, Colour — the recipe's.
struct MacPrintFileRows: View {
    @Binding var recipe: ExportRecipe
    /// A picture of the batch has Enable HDR on: the Format row says the sheet is written without it.
    let anyHDR: Bool

    var body: some View {
        GroupBox(radius: 14) {
            ExportRow(label: L("Format"), height: anyHDR ? 68 : 46, sub: anyHDR ? L("A print sheet is written without HDR.") : nil) {
                SegmentedSwitch(options: [ExportRecipe.Format.jpeg, .tiff],
                                selection: Binding(get: { recipe.sheetFormat }, set: { recipe.format = $0 }),
                                title: \.rawValue, segmentWidth: 64)
                    .accessibilityIdentifier("print.format")
            }
            .modifier(PrintSeparated())
            QualitySliderRow(recipe: Binding(get: { recipe.forSheet }, set: {
                recipe.quality = $0.quality
                recipe.jpegByteLimit = $0.jpegByteLimit
            }))
                .modifier(PrintSeparated())
            ColourRow(recipe: $recipe)
        }
        .padding(.horizontal, Theme.Metric.margin)
        .padding(.top, 18)
    }
}

// MARK: - the parts

/// One print recipe's chip: the export recipes' look, its name whole.
private struct PrintChip: View {
    let title: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Font.ui(12.5, .semibold))
                .lineLimit(1)
                .hidden()
                .overlay {
                    Text(title).font(Theme.Font.ui(12.5, on ? .semibold : .medium))
                        .foregroundStyle(on ? Theme.onSelection : Theme.secondaryText)
                        .lineLimit(1).fixedSize()
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Capsule().fill(on ? Theme.selection : Theme.card))
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
        .fixedSize()
    }
}

/// A segmented switch whose segments are glyphs (or a word where an option has none), each named for VoiceOver.
struct MacGlyphSwitch<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let id: String
    /// An option's name and its SF Symbol; nil draws the name.
    let face: (Option) -> (String, String?)
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { option in
                let on = option == selection
                let (name, glyph) = face(option)
                Group {
                    if let glyph { Image(systemName: glyph).font(.system(size: 13, weight: on ? .semibold : .regular)) }
                    else { Text(name).font(Theme.Font.ui(12.5, on ? .semibold : .medium)).lineLimit(1).fixedSize() }
                }
                .foregroundStyle(on ? Theme.onSelection : Theme.secondaryText)
                .frame(width: glyph == nil ? 54 : 40, height: 28)
                .background {
                    if on { Capsule().fill(Theme.selection).padding(2).matchedGeometryEffect(id: "thumb", in: thumb) }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { selection = option } }
                .accessibilityElement()
                .accessibilityLabel(name)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { selection = option }
                .accessibilityIdentifier(id)
            }
        }
        .background(Capsule().fill(Theme.field))
    }
}

/// The 3 × 3: where the picture stands in the cell (Fit), or which part of it is kept (Fill).
struct MacPositionPicker: View {
    @Binding var position: PrintLayout.Position

    var body: some View {
        VStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { column in
                        let p = PrintLayout.Position(column: column, row: row)
                        let on = p == position
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(on ? Theme.selection : Theme.field)
                            .frame(width: 18, height: 14)
                            .contentShape(Rectangle())
                            .onTapGesture { position = p }
                            .accessibilityElement()
                            .accessibilityLabel(Self.name(p))
                            .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { position = p }
                            .accessibilityIdentifier("print.position.\(column)\(row)")
                    }
                }
            }
        }
    }

    static func name(_ p: PrintLayout.Position) -> String {
        let names = [[L("Top left"), L("Top"), L("Top right")], [L("Left"), L("Centre"), L("Right")],
                     [L("Bottom left"), L("Bottom"), L("Bottom right")]]
        return names[p.row][p.column]
    }
}

private struct PrintSeparated: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) { RowSeparator(leading: 14).offset(y: 0.5) }
    }
}

// MARK: - the preview

/// The sheet, as the plan lays it: paper white on the page's ground with a hairline edge, the picture as the canvas has
/// it (`MacShownFrame`) in its rectangle, and the guides (the margins dashed, the border's inner edge a hairline) where
/// asked; under it the paper's line and the picture's (`PrintSheetPlan.paperLine`, `pictureLine`).
struct MacPrintSheetPreview: View {
    let plan: PrintSheetPlan?
    /// The picture, as the canvas has it; nil with none to show.
    let frame: LibraryFrame?
    let live: Layer2Live?
    @Binding var guides: Bool

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let pad: CGFloat = 28
                let room = CGSize(width: max(geo.size.width - pad * 2, 1), height: max(geo.size.height - pad * 2, 1))
                ZStack {
                    if let plan, plan.sheet.width > 0, plan.sheet.height > 0 {
                        sheet(plan, room: room)
                    } else {
                        Text(L("No image selected")).font(MacMetric.font(13)).foregroundStyle(Theme.dim)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            lines
        }
        .background(Theme.background)
        #if DEBUG
        .background { GeometryReader { g in Color.clear.onChange(of: g.size.width, initial: true) { _, w in MacPrintSheetPreview.roomWidth = w } } }
        #endif
    }

    /// The sheet at one scale: every rectangle the plan's pixels times it.
    @ViewBuilder private func sheet(_ plan: PrintSheetPlan, room: CGSize) -> some View {
        let s = min(room.width / CGFloat(plan.sheet.width), room.height / CGFloat(plan.sheet.height))
        let size = CGSize(width: CGFloat(plan.sheet.width) * s, height: CGFloat(plan.sheet.height) * s)
        let rect = { (b: PrintSheetPlan.Box) -> CGRect in
            CGRect(x: CGFloat(b.minX) * s, y: CGFloat(b.minY) * s, width: CGFloat(b.width) * s, height: CGFloat(b.height) * s)
        }
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.white)
            if plan.refusal == nil, let frame {
                let (placed, shown) = Self.laid(plan, rect)
                FrameView(frame: frame, pointSize: max(placed.width, placed.height), contentMode: .fill, live: live)
                    .frame(width: placed.width, height: placed.height)
                    .offset(x: placed.minX, y: placed.minY)
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .mask(alignment: .topLeading) {
                        Rectangle().frame(width: shown.width, height: shown.height).offset(x: shown.minX, y: shown.minY)
                    }
                    .overlay(alignment: .topLeading) {
                        MacDevelopVeil(frame: frame, ring: MacMetric.pt(26), words: false)
                            .frame(width: shown.width, height: shown.height).offset(x: shown.minX, y: shown.minY)
                    }
            }
            if guides, !plan.cell.isEmpty {
                let cell = rect(plan.cell)
                Rectangle().strokeBorder(Theme.dim, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .frame(width: cell.width, height: cell.height).offset(x: cell.minX, y: cell.minY)
                if plan.refusal == nil, plan.layout.borderMM > 0 {
                    let inner = rect(plan.picture)
                    Rectangle().strokeBorder(Theme.dim, lineWidth: 0.5)
                        .frame(width: inner.width, height: inner.height).offset(x: inner.minX, y: inner.minY)
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(Rectangle().strokeBorder(Theme.rule, lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("The sheet"))
        .accessibilityValue(plan.paperLine + ". " + plan.pictureLine)
        .accessibilityIdentifier("print.sheet")
        #if DEBUG
        .background { GeometryReader { g in Color.clear.onChange(of: g.frame(in: .global), initial: true) { _, r in MacPrintSheetPreview.sheetRect = r } } }
        #endif
    }

    /// The picture's whole rectangle and the part of it on the sheet: the plan's, scaled.
    private static func laid(_ plan: PrintSheetPlan, _ rect: (PrintSheetPlan.Box) -> CGRect) -> (CGRect, CGRect) {
        var placed = rect(plan.placed), shown = rect(plan.picture)
        #if DEBUG
        if MacPrintLayoutCheck.previewOwnArithmetic {
            // `--print-layout-check-break preview`: the picture laid from the cell's corner, the border and the position forgotten.
            let cell = rect(plan.cell)
            placed.origin = cell.origin
            shown.origin = cell.origin
        }
        #endif
        return (placed, shown)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let plan {
                // Wrapped, never cut: a narrow sheet cut this line to "4…" (2026-11-25 review).
                Text(plan.paperLine).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                if let refusal = plan.refusal {
                    Text(refusal.text).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("print.refusal")
                } else {
                    Text(plan.pictureLine).font(MacMetric.font(12, .medium)).foregroundStyle(plan.isShort ? Theme.danger : Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("print.picture.line")
                    if let cut = plan.cutLine {
                        Text(cut).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Spacer()
                Button { guides.toggle() } label: {
                    HStack(spacing: MacMetric.pt(5)) {
                        Image(systemName: guides ? "checkmark.square.fill" : "square")
                            .font(MacMetric.font(13)).foregroundStyle(guides ? Theme.accent : Theme.dim)
                        Text(L("Show guides")).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.secondaryText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(guides ? .isSelected : [])
                .accessibilityIdentifier("print.guides")
            }
        }
        .padding(.horizontal, MacMetric.pt(14))
        .padding(.bottom, MacMetric.pt(12))
        .frame(maxWidth: .infinity, alignment: .leading)
        #if DEBUG
        .onChange(of: plan, initial: true) { _, p in MacPrintSheetPreview.drawn = p }
        #endif
    }
}

#if DEBUG
extension MacPrintSheetPreview {
    /// Where the sheet was last laid out in the window, and the plan it drew (`MacPrintLayoutCheck`).
    static var sheetRect: CGRect = .zero
    /// The preview's whole width, points: the sheet and its lines' room (`MacPrintLayoutCheck` E).
    static var roomWidth: CGFloat = 0
    static var drawn: PrintSheetPlan?
}
#endif
