//  PrintLayout.swift — a print sheet: one picture on a sheet of paper, kept in millimetres, and **the one plan of its
//  pixels** (DESIGN 2.5.0 §8.2; docs/rfc/2026-11-22-print-layout.md, "Layout and output").
//
//  A layout is the paper, its orientation, the four margins (the paper left bare around the cell), the photo border
//  (white round the picture, inside the cell), Fit or Fill, the 3 × 3 position and the PPI. All of it is kept in
//  millimetres; the unit under Margins only says how the numbers are written (`PrintLayout.Unit`).
//
//  **One plan** (`PrintSheetPlan.make`): the sheet, its cell, the area the border leaves, the picture's whole rectangle
//  and the part of it on the sheet, worked out in millimetres in that order, and then each *edge* converted once —
//  its millimetres × PPI ÷ 25.4, rounded (`PrintMeasure.pixels`, the export's one conversion) — so a width is always
//  the difference of two edges and margins, border and picture add up to the sheet to the pixel. Rounding each width
//  instead lets the pieces drift a pixel apart (the self-test's broken rule, `tools/print_layout_selftest.swift`).
//  The Export page's preview draws this plan (`MacPrintSheetPreview`) and the writer composes this plan
//  (`PrintSheetComposer`): neither has arithmetic of its own.
//
//  - **Fit** puts the whole picture inside the area, at the 3 × 3 position where it does not fill it; **Fill** covers
//    the area and cuts the overflow, the position choosing which part is kept (`cut` says how much).
//  - **Auto** turns the sheet to the picture: landscape for a landscape picture, portrait otherwise (a square too).
//  - **A layout that cannot be made is refused, never altered**: margins and border that leave no room (`noRoom`), a
//    sheet larger than this Mac makes (`tooLarge`), or no picture to place (`noPicture`). The layout keeps every value.
//  - **Never more pixels than the picture has**: `needed` is what the sheet asks of the picture; the export renders it
//    no larger than the picture's own pixels, and `effectivePPI` says what it then prints at.
//
//  Foundation only: no view, no engine. `tools/print_layout_selftest.swift` holds it with no app.

import Foundation

struct PrintLayout: Codable, Hashable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey {
        case paper = "paper", customWidthMM = "custom_width_mm", customHeightMM = "custom_height_mm",
             orientation = "orientation", margins = "margins_mm", linked = "margins_linked", unit = "unit",
             borderMM = "border_mm", placement = "placement", position = "position", ppi = "ppi"
    }

    /// The sheets offered, each named in its own unit, and Custom.
    enum Paper: String, Codable, CaseIterable, Sendable {
        case a5 = "A5", a4 = "A4", a3 = "A3", a3Plus = "A3+", letter = "Letter", legal = "Legal", tabloid = "Tabloid",
             in4x6 = "4x6in", in5x7 = "5x7in", in8x10 = "8x10in", in11x14 = "11x14in", in13x19 = "13x19in", custom = "custom"

        /// Its size upright (width ≤ height), millimetres; nil for Custom.
        var portraitMM: (width: Double, height: Double)? {
            let i = PrintMeasure.mmPerInch
            switch self {
            case .a5: return (148, 210)
            case .a4: return (210, 297)
            case .a3: return (297, 420)
            case .a3Plus: return (329, 483)
            case .letter: return (8.5 * i, 11 * i)
            case .legal: return (8.5 * i, 14 * i)
            case .tabloid: return (11 * i, 17 * i)
            case .in4x6: return (4 * i, 6 * i)
            case .in5x7: return (5 * i, 7 * i)
            case .in8x10: return (8 * i, 10 * i)
            case .in11x14: return (11 * i, 14 * i)
            case .in13x19: return (13 * i, 19 * i)
            case .custom: return nil
            }
        }

        /// The unit it is named in: ISO's sizes in millimetres, the rest in inches.
        var namedUnit: PrintLayout.Unit {
            switch self {
            case .a5, .a4, .a3, .a3Plus, .custom: .mm
            default: .inch
            }
        }

        /// The pop-up's word: "A4", "Letter", "8 × 10 in", "Custom".
        var title: String {
            switch self {
            case .a5, .a4, .a3, .a3Plus: return rawValue
            case .letter: return L("Letter", as: "a paper size")
            case .legal: return L("Legal", as: "a paper size")
            case .tabloid: return L("Tabloid", as: "a paper size")
            case .custom: return L("Custom", as: "a paper size")
            default:
                let s = portraitMM!
                return L("\(PrintMeasure.text(s.width, .inch)) × \(PrintMeasure.text(s.height, .inch)) in")
            }
        }
    }

    enum Orientation: String, Codable, CaseIterable, Sendable {
        /// The sheet turns to the picture.
        case auto = "auto", portrait = "portrait", landscape = "landscape"
    }

    /// How the margins and the sizes are written. The layout itself is millimetres whatever this says.
    enum Unit: String, Codable, CaseIterable, Sendable {
        case mm = "mm", cm = "cm", inch = "in"
        var millimetres: Double {
            switch self {
            case .mm: 1
            case .cm: 10
            case .inch: PrintMeasure.mmPerInch
            }
        }
        var title: String {
            switch self {
            case .mm: L("mm")
            case .cm: L("cm")
            case .inch: L("in")
            }
        }
        /// Places a measure is written to: 0.1 mm, 0.01 cm, 0.01 in.
        var decimals: Int { self == .mm ? 1 : 2 }
        /// A measure written in this unit, as `PrintMeasure.text` writes a print's: "210", "0.5", "1.27".
        func text(_ mm: Double, places: Int? = nil) -> String {
            var s = String(format: "%.\(places ?? decimals)f", locale: Locale(identifier: "en_US_POSIX"), mm / millimetres)
            while s.contains("."), s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
            return s == "-0" ? "0" : s
        }
    }

    enum Placement: String, Codable, CaseIterable, Sendable {
        /// The whole picture inside what is left.
        case fit = "fit"
        /// What is left covered; the picture's overflow is cut.
        case fill = "fill"
    }

    /// Where the picture stands in the area (Fit), or which part of it is kept (Fill): a column and a row, 0…2 each.
    struct Position: Codable, Hashable, Sendable {
        enum CodingKeys: String, CodingKey { case column = "column", row = "row" }
        var column: Int
        var row: Int
        static let centre = Position(column: 1, row: 1)
        static let all: [Position] = (0..<3).flatMap { r in (0..<3).map { Position(column: $0, row: r) } }

        init(column: Int, row: Int) {
            self.column = column.clamped(to: 0...2)
            self.row = row.clamped(to: 0...2)
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(column: (try? c.decode(Int.self, forKey: .column)) ?? 1, row: (try? c.decode(Int.self, forKey: .row)) ?? 1)
        }
    }

    /// The paper left bare round the cell, millimetres.
    struct Margins: Codable, Hashable, Sendable {
        enum CodingKeys: String, CodingKey { case top = "top", left = "left", bottom = "bottom", right = "right" }
        var top: Double
        var left: Double
        var bottom: Double
        var right: Double

        init(top: Double, left: Double, bottom: Double, right: Double) {
            self.top = top; self.left = left; self.bottom = bottom; self.right = right
        }
        init(all: Double) { self.init(top: all, left: all, bottom: all, right: all) }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func v(_ k: CodingKeys) -> Double { (try? c.decode(Double.self, forKey: k)) ?? PrintLayout.defaultMarginMM }
            self.init(top: v(.top), left: v(.left), bottom: v(.bottom), right: v(.right))
        }
        var isEqual: Bool { top == left && left == bottom && bottom == right }
        var held: Margins {
            func h(_ x: Double) -> Double { x.isFinite ? x.clamped(to: PrintLayout.marginRange) : PrintLayout.defaultMarginMM }
            return Margins(top: h(top), left: h(left), bottom: h(bottom), right: h(right))
        }
    }

    static let defaultMarginMM = 10.0
    /// A margin: none to a metre. A metre of margin leaves no sheet anyone prints on room for a picture: refused, kept.
    static let marginRange = 0.0...1_000.0
    /// The photo border's slider and field (DESIGN §8.2): none to 50 mm.
    static let borderRange = 0.0...50.0

    var paper: Paper = .a4
    /// Custom's two measures, as typed (the orientation turns them like any paper's).
    var customWidthMM = 210.0
    var customHeightMM = 297.0
    var orientation: Orientation = .auto
    var margins = Margins(all: PrintLayout.defaultMarginMM)
    /// The link that holds the four margins equal.
    var linked = true
    var unit: Unit = .mm
    var borderMM = 0.0
    var placement: Placement = .fit
    var position: Position = .centre
    var ppi = PrintMeasure.defaultPPI

    init(paper: Paper = .a4, margins: Margins = Margins(all: PrintLayout.defaultMarginMM), unit: Unit = .mm) {
        self.paper = paper
        self.margins = margins
        self.unit = unit
    }

    /// The paper's own size, upright as named (Custom as typed), millimetres.
    var paperMM: (width: Double, height: Double) {
        paper.portraitMM ?? (customWidthMM, customHeightMM)
    }

    /// Every value held to what a layout can be: margins and border to their ranges, Custom to a print's measures
    /// (`PrintMeasure.mmRange`), the PPI to Resolution's. A value that is not a number takes its default.
    var held: PrintLayout {
        var h = self
        h.margins = margins.held
        h.borderMM = borderMM.isFinite ? borderMM.clamped(to: Self.borderRange) : 0
        h.customWidthMM = customWidthMM.isFinite ? customWidthMM.clamped(to: PrintMeasure.mmRange) : 210
        h.customHeightMM = customHeightMM.isFinite ? customHeightMM.clamped(to: PrintMeasure.mmRange) : 297
        h.ppi = ppi.clamped(to: PrintMeasure.ppiRange)
        return h
    }

    /// Read leniently, as a recipe is (`ExportRecipe.init(from:)`): a field this build does not know, or one it cannot
    /// read, takes its default and the rest is kept; every value is held to its range.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        paper = (try? c.decode(Paper.self, forKey: .paper)) ?? paper
        customWidthMM = (try? c.decode(Double.self, forKey: .customWidthMM)) ?? customWidthMM
        customHeightMM = (try? c.decode(Double.self, forKey: .customHeightMM)) ?? customHeightMM
        orientation = (try? c.decode(Orientation.self, forKey: .orientation)) ?? orientation
        margins = (try? c.decode(Margins.self, forKey: .margins)) ?? margins
        linked = (try? c.decode(Bool.self, forKey: .linked)) ?? linked
        unit = (try? c.decode(Unit.self, forKey: .unit)) ?? unit
        borderMM = (try? c.decode(Double.self, forKey: .borderMM)) ?? borderMM
        placement = (try? c.decode(Placement.self, forKey: .placement)) ?? placement
        position = (try? c.decode(Position.self, forKey: .position)) ?? position
        ppi = (try? c.decode(Int.self, forKey: .ppi)) ?? ppi
        self = held
    }
}

/// The one plan of a sheet's pixels (`PrintLayout`'s header): what the preview draws and the writer writes.
struct PrintSheetPlan: Equatable, Sendable {
    /// A rectangle of the sheet's pixels, by its edges: x right, y down, from the sheet's top left.
    struct Box: Equatable, Sendable {
        var minX: Int, minY: Int, maxX: Int, maxY: Int
        var width: Int { maxX - minX }
        var height: Int { maxY - minY }
        var isEmpty: Bool { width <= 0 || height <= 0 }
        var size: PixelSize { PixelSize(width: max(width, 0), height: max(height, 0)) }
        static let zero = Box(minX: 0, minY: 0, maxX: 0, maxY: 0)
        func contains(x: Int, y: Int) -> Bool { x >= minX && x < maxX && y >= minY && y < maxY }
    }

    /// A rectangle in millimetres, from the sheet's top left.
    struct Area: Equatable, Sendable {
        var x: Double, y: Double, width: Double, height: Double
        var maxX: Double { x + width }
        var maxY: Double { y + height }
        static let zero = Area(x: 0, y: 0, width: 0, height: 0)
    }

    enum Refusal: Equatable, Sendable {
        /// The margins and the border leave no room for the picture.
        case noRoom
        /// The sheet has more pixels than this Mac makes (`DevicePolicy.developCapMegapixels`).
        case tooLarge(megapixels: Double, limit: Double)
        /// No picture to place (its size is not known).
        case noPicture
        /// Fill would scale the whole picture past this Mac's limit before cutting it (`PrintSheetComposer` makes the
        /// whole picture at its place's size, then cuts it to the area): a 10:1 picture on 13 × 19 in at 600 PPI asked
        /// 72,340 × 7,234 px, about 4 GB at 16 bits (2026-11-25). Where the picture lands is the plan's as before.
        case fillTooLarge(megapixels: Double, limit: Double)

        /// In the page's words.
        var text: String {
            switch self {
            case .noRoom: L("The margins and the border leave no room for the picture.")
            case .tooLarge(let mp, let limit):
                L("This sheet is \(Int(mp.rounded())) MP, more than the \(Int(limit)) MP this Mac makes. Choose a smaller paper or a lower PPI.")
            case .noPicture: L("There is no picture to place on the sheet.")
            case .fillTooLarge(let mp, let limit):
                L("Fill would make this picture \(Int(mp.rounded())) MP before cutting it, more than the \(Int(limit)) MP this Mac makes. Choose Fit, a smaller paper or a lower PPI.")
            }
        }
    }

    /// The layout the plan is of, held (`PrintLayout.held`).
    var layout: PrintLayout
    var ppi: Int
    /// The sheet as it is laid: turned to landscape or not.
    var landscape: Bool
    var sheetMM: Area
    var cellMM: Area
    var areaMM: Area
    /// The whole picture, millimetres: Fill's is larger than the area, and cut to it.
    var placedMM: Area
    /// The picture's own pixels (the finished picture at full size: its crop, its turn, its film).
    var source: PixelSize

    /// The sheet's pixels: the file's.
    var sheet: PixelSize
    /// The paper inside the margins.
    var cell: Box
    /// The cell inside the border: where the picture may stand.
    var area: Box
    /// The whole picture on the sheet, at the size it is drawn: Fill's reaches past the area.
    var placed: Box
    /// What of the picture is on the sheet: `placed`, cut to the area. Everything else of the sheet is paper white.
    var picture: Box
    /// Why the sheet cannot be made; nil when it can.
    var refusal: Refusal?

    /// The pixels the sheet asks of the picture: its whole rectangle's. The export never renders more than the
    /// picture has (`ExportPlan`); the composer scales what it gets to this.
    var needed: PixelSize { placed.size }
    /// The share of the picture's width and of its height Fill cuts away, 0…1.
    var cutWidth: Double { placedMM.width > 0 ? max(0, 1 - areaMM.width / placedMM.width) : 0 }
    var cutHeight: Double { placedMM.height > 0 ? max(0, 1 - areaMM.height / placedMM.height) : 0 }
    /// The PPI the picture prints at where it has fewer pixels than its place asks at `ppi` (whole, rounded down: never
    /// claimed higher than it is); nil where it has enough.
    var effectivePPI: Int? {
        guard refusal == nil, placed.width > 0, placed.height > 0, source.width > 0 else { return nil }
        guard source.width < placed.width || source.height < placed.height else { return nil }
        let along = min(Double(source.width) / Double(placed.width), Double(source.height) / Double(placed.height))
        return max(1, Int((Double(ppi) * along + 1e-9).rounded(.down)))
    }
    /// The picture on the sheet, millimetres, as the file prints it: its pixels at the PPI.
    var pictureWidthMM: Double { PrintMeasure.millimetres(picture.width, ppi: ppi) }
    var pictureHeightMM: Double { PrintMeasure.millimetres(picture.height, ppi: ppi) }

    /// The plan of `layout` for a picture of `picture` pixels, on a Mac that makes sheets of at most `limitMegapixels`.
    static func make(_ layout: PrintLayout, picture: PixelSize, limitMegapixels: Double) -> PrintSheetPlan {
        let l = layout.held
        let ppi = l.ppi
        let paper = l.paperMM
        let pictureLandscape = picture.width > picture.height
        let landscape: Bool = switch l.orientation {
        case .auto: pictureLandscape
        case .portrait: false
        case .landscape: true
        }
        let long = max(paper.width, paper.height), short = min(paper.width, paper.height)
        let sheetMM = Area(x: 0, y: 0, width: landscape ? long : short, height: landscape ? short : long)
        let m = l.margins
        let cellMM = Area(x: m.left, y: m.top, width: sheetMM.width - m.left - m.right, height: sheetMM.height - m.top - m.bottom)
        let b = l.borderMM
        let areaMM = Area(x: cellMM.x + b, y: cellMM.y + b, width: cellMM.width - 2 * b, height: cellMM.height - 2 * b)

        // Edges, each rounded once (`PrintMeasure.pixels`): a width is the difference of two of them.
        func px(_ mm: Double) -> Int { PrintMeasure.pixels(mm, ppi: ppi) }
        func box(_ a: Area) -> Box { Box(minX: px(a.x), minY: px(a.y), maxX: px(a.maxX), maxY: px(a.maxY)) }

        let sheet = PixelSize(width: px(sheetMM.width), height: px(sheetMM.height))
        var plan = PrintSheetPlan(layout: l, ppi: ppi, landscape: landscape, sheetMM: sheetMM, cellMM: cellMM, areaMM: areaMM,
                                  placedMM: .zero, source: picture, sheet: sheet, cell: box(cellMM), area: box(areaMM),
                                  placed: .zero, picture: .zero, refusal: nil)
        if sheet.megapixels > limitMegapixels {
            plan.refusal = .tooLarge(megapixels: sheet.megapixels, limit: limitMegapixels)
        }
        guard picture.width > 0, picture.height > 0 else {
            plan.refusal = plan.refusal ?? .noPicture
            return plan
        }
        guard areaMM.width > 0, areaMM.height > 0, !plan.area.isEmpty else {
            // Every value kept: the plan only says why it cannot be made.
            plan.refusal = .noRoom
            return plan
        }
        // The whole picture, in millimetres: inside the area (Fit), or covering it (Fill).
        let r = Double(picture.width) / Double(picture.height)
        let wider = r > areaMM.width / areaMM.height
        let w: Double, h: Double
        switch l.placement {
        case .fit: (w, h) = wider ? (areaMM.width, areaMM.width / r) : (areaMM.height * r, areaMM.height)
        case .fill: (w, h) = wider ? (areaMM.height * r, areaMM.height) : (areaMM.width, areaMM.width / r)
        }
        // The 3 × 3: where it stands where it does not fill the area, or which part is kept where it overflows it.
        let x = areaMM.x + (areaMM.width - w) * Double(l.position.column) / 2
        let y = areaMM.y + (areaMM.height - h) * Double(l.position.row) / 2
        plan.placedMM = Area(x: x, y: y, width: w, height: h)
        plan.placed = box(plan.placedMM)
        // On the sheet: the whole picture, cut to the area (Fill's overflow; Fit's is the picture itself).
        plan.picture = Box(minX: max(plan.placed.minX, plan.area.minX), minY: max(plan.placed.minY, plan.area.minY),
                           maxX: min(plan.placed.maxX, plan.area.maxX), maxY: min(plan.placed.maxY, plan.area.maxY))
        if plan.picture.isEmpty || plan.placed.isEmpty { plan.refusal = plan.refusal ?? .noRoom }
        // Fill's whole picture is scaled before it is cut: refused, and said, where that buffer would pass the limit the
        // sheet itself is held to. Fit's picture is scaled straight into the sheet, which is the sheet's own bound.
        if plan.refusal == nil, plan.placed != plan.picture, plan.placed.size.megapixels > limitMegapixels {
            plan.refusal = .fillTooLarge(megapixels: plan.placed.size.megapixels, limit: limitMegapixels)
        }
        return plan
    }

    // MARK: words

    /// "A4 · 210 × 297 mm · 2,480 × 3,508 px": the paper, its size in the layout's unit, its pixels.
    var paperLine: String {
        let u = layout.unit
        return layout.paper.title + " · " + L("\(u.text(sheetMM.width)) × \(u.text(sheetMM.height)) \(u.title)")
            + " · " + L("\(sheet.text) px")
    }

    /// "Picture 180 × 120 mm · 2,126 × 1,417 px", or, where the picture has fewer pixels than its place asks, its real
    /// resolution (`isShort`): "Picture 180 × 120 mm at 212 PPI: fewer pixels than 300 PPI asks for."
    var pictureLine: String {
        let u = layout.unit
        let w = u.text(pictureWidthMM), h = u.text(pictureHeightMM)
        if let low = effectivePPI {
            return L("Picture \(w) × \(h) \(u.title) at \(low) PPI: fewer pixels than \(ppi) PPI asks for.")
        }
        return L("Picture \(w) × \(h) \(u.title)") + " · " + L("\(picture.size.text) px")
    }

    /// The picture has fewer pixels than its place asks: the line is said in danger.
    var isShort: Bool { effectivePPI != nil }

    /// Fill's cut: "Cuts 6 % of the picture's width"; nil where nothing is cut.
    var cutLine: String? {
        let wcut = Int((cutWidth * 100).rounded()), hcut = Int((cutHeight * 100).rounded())
        if wcut >= 1 { return L("Cuts \(wcut) % of the picture's width") }
        if hcut >= 1 { return L("Cuts \(hcut) % of the picture's height") }
        if cutWidth > 0.0005 || cutHeight > 0.0005 { return L("Cuts less than 1 % of the picture") }
        return nil
    }
}

/// A print recipe: a whole layout under a name (DESIGN §8.2's chips), kept apart from a picture's edit and from the
/// export recipes (`PrintRecipeStore`).
struct PrintRecipe: Codable, Hashable, Sendable, Identifiable {
    enum CodingKeys: String, CodingKey { case id = "id", name = "name", layout = "layout" }
    var id = UUID()
    var name: String
    var layout: PrintLayout

    init(id: UUID = UUID(), name: String, layout: PrintLayout) {
        self.id = id
        self.name = name
        self.layout = layout
    }

    /// The three the app comes with: A4, Letter, 8 × 10 in, each with 10 mm margins and no border. Fixed ids, so a
    /// file that names one finds it in every build.
    static let builtIn: [PrintRecipe] = [
        PrintRecipe(id: UUID(uuidString: "5B1D0101-0000-4000-8000-5052494E5452")!, name: "A4", layout: PrintLayout(paper: .a4)),
        PrintRecipe(id: UUID(uuidString: "5B1D0102-0000-4000-8000-5052494E5452")!, name: "Letter", layout: PrintLayout(paper: .letter, unit: .inch)),
        PrintRecipe(id: UUID(uuidString: "5B1D0103-0000-4000-8000-5052494E5452")!, name: "8 × 10 in", layout: PrintLayout(paper: .in8x10, unit: .inch)),
    ]

    /// The chip's word: a built-in's in the page's language, a saved one's as it was saved.
    var shownName: String {
        switch id {
        case Self.builtIn[1].id where name == "Letter": L("Letter", as: "a paper size")
        case Self.builtIn[2].id where name == "8 × 10 in": PrintLayout.Paper.in8x10.title
        default: name
        }
    }

    /// The longest name a recipe is saved under, as an export recipe's (`ExportRecipe.longestTitle`).
    static func cleanName(_ raw: String) -> String? { ExportRecipe.cleanTitle(raw) }
}
