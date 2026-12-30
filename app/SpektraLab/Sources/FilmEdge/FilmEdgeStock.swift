//  FilmEdgeStock.swift — what a stock's own film edge carries.
//
//  The engine prints each stock's edge from its own table (`kEdgeLooks`,
//  `dx_extract_for`; `engine/src/pipeline/overscan.cpp`, measured on the
//  owner's strips 2026-10-03): which layout, whether there is a DX code and
//  which number it carries. The table below is that table, by profile id, so
//  the page can say what a film's edge has before it is developed — and say
//  the same thing the develop then shows. A stock not listed has no print
//  (`print`): its film edge is the film without the maker's marks, as in the
//  engine (the owner, 2026-12-21: a print nobody has seen is not drawn).
//
//  **Names.** The engine is handed the edge's words by the host
//  (`overscan_edge_text`): the film's own words where it prints something
//  other than its name (`EdgeWords`: `KODAK GB 200-7`, `FUJI RDPIII`,
//  `EASTMAN 5219`…, 135 and 120 apart), else its name in capitals. The engine
//  draws no maker's name of its own: the maker's mark that Fujifilm's 120
//  layout prints apart, before every even frame number, is the first word of
//  the host's text. Two things on a film edge are not the host's: the DX bars,
//  which encode the stock's DX number, and the code `EFCDCD` that the engine
//  prints after the name on Pro 400H's 120 edge. Both are shown here as the
//  engine renders them.

import SwiftUI

/// What the manufacturer printed on the rebate of 135 film.
enum Edge135: Sendable {
    /// DX bars, Helvetica, the name on the top band, `N` / `NA` and an arrow below.
    case kodak
    /// No bars; Fujifilm's dot faces, bold numbers on both bands, `36 ⇨ 12A`.
    case fujiSlide
    /// 14.1 mm DX bars, numbers in Fujifilm's dots on both bands.
    case fujiNeg
    /// One line beside the bottom perforations, dashes, no bars, no numbers.
    case cine
    /// Kodak's two bands turned half a turn: 13.06 mm DX bars and the numbers
    /// along the top band, the name in a square 5 × 7 face reading upside down
    /// along the bottom one (HP5 Plus).
    case ilford
    case fp4
}

/// What the manufacturer printed on the rebate of 120 film.
enum Edge120: Sendable {
    /// Numbers and the name on one edge, triangles and digits on the other.
    case kodak
    /// One edge only, in 5 × 7 dots: the maker's mark (the host's first word),
    /// the number, a tack, the name.
    case fuji
    /// AF3-207U pp. 19 and 79. Maker above and the number after an outlined arrow below.
    case fujiDual
    case delta400
}

struct EdgeLook: Sendable {
    let k135: Edge135
    let k120: Edge120
    /// Kodak layout: regular-weight numbers and name tail (C200).
    var lightNumbers = false
    /// Fujifilm 120: the code after the stock name (`EFCDCD` on Pro 400H).
    var code = ""
    /// The DX number (part 1 × 16 + part 2), or nil: no bars.
    var dx: Int? = nil
    /// The marks' colour as a print shows them, 135 and 120: the references'
    /// (R, G, B) against their own rebate, normalised to the largest. Hue
    /// only — the engine exposes the marks through the film, it does not paint
    /// them, so this is for the picture a build without the engine draws.
    var ink135: (Double, Double, Double) = (1, 0.80, 0.50)
    var ink120: (Double, Double, Double) = (1, 0.80, 0.55)
    /// Fujifilm's 135 stripes for a stock whose family does not carry them (`stripes135`).
    var stripes = false
    /// Kodak 135: two blocks after the name on the top band (Portra NC/VC; the engine's `name_blocks`).
    var nameBlocks = false
    /// The maker's print is known (a reference, or a design the owner adopted). False: no name, numbers, arrows
    /// or bars on any gauge, the film edge and the date back as ever, Fujifilm's 135 stripes where the family
    /// carries them (the engine's `EdgeLook::print`; the owner, 2026-12-21).
    var print = true
    enum GuidePrint: Sendable { case both, only135, only120 }
    var guide: GuidePrint? = nil
    var photographed: Bool { k135 == .fp4 || k120 == .delta400 }

    func prints(on gauge: String) -> Bool {
        guard let guide else { return print }
        switch gauge {
        case "135": return guide != .only120
        case "120": return guide != .only135
        default: return false
        }
    }

    /// Fujifilm's red and green factory stripes on every 135-gauge edge (135, half, XPan, 135 Full Width), never
    /// on 120: the colour negatives' edge (the owner, 2026-11-11), so every stock with Fujifilm's negative 135
    /// layout carries them and a Fujifilm negative added later needs only its row; never the slides' layout
    /// (Velvia, Provia, Acros). The engine's `edge_stripes_135` (overscan.cpp).
    var stripes135: Bool { k135 == .fujiNeg || stripes }

    static let fallback = EdgeLook(k135: .kodak, k120: .kodak, print: false)

    static let table: [String: EdgeLook] = [
        "kodak_gold_200": EdgeLook(k135: .kodak, k120: .kodak, dx: 1548, ink120: (1, 0.83, 0.68)),
        "kodak_portra_160": EdgeLook(k135: .kodak, k120: .kodak, dx: 1534, ink135: (1, 0.82, 0.43)),
        "kodak_portra_400": EdgeLook(k135: .kodak, k120: .kodak, dx: 1277, ink120: (1, 0.83, 0.60)),
        "kodak_portra_800": EdgeLook(k135: .kodak, k120: .kodak, dx: 1278, ink135: (1, 0.74, 0.35)),
        "kodak_portra_800_push1": EdgeLook(k135: .kodak, k120: .kodak, dx: 1278, ink135: (1, 0.74, 0.35)),
        "kodak_portra_800_push2": EdgeLook(k135: .kodak, k120: .kodak, dx: 1278, ink135: (1, 0.74, 0.35)),
        "kodak_ultramax_400": EdgeLook(k135: .kodak, k120: .kodak, dx: 1313, ink135: (1, 0.80, 0.57)),
        "kodak_ektar_100": EdgeLook(k135: .kodak, k120: .kodak, dx: 1307, ink120: (1, 0.77, 0.46)),
        // Portra 160NC/VC and 400NC/VC (the product's own profiles, from E-190): the owner's 160NC
        // strips, 135 and 120; the other three share its design. DX 1275 read back off the 135
        // strip; the database's same series gives 1275 to 160VC and 1277 to 400NC/400VC.
        "kodak_portra_160nc": EdgeLook(k135: .kodak, k120: .kodak, dx: 1275, ink135: (1, 0.83, 0.60),
                                       ink120: (1, 0.61, 0.43), nameBlocks: true),
        "kodak_portra_160vc": EdgeLook(k135: .kodak, k120: .kodak, dx: 1275, ink135: (1, 0.83, 0.60),
                                       ink120: (1, 0.61, 0.43), nameBlocks: true),
        "kodak_portra_400nc": EdgeLook(k135: .kodak, k120: .kodak, dx: 1277, ink135: (1, 0.83, 0.60),
                                       ink120: (1, 0.61, 0.43), nameBlocks: true),
        "kodak_portra_400vc": EdgeLook(k135: .kodak, k120: .kodak, dx: 1277, ink135: (1, 0.83, 0.60),
                                       ink120: (1, 0.61, 0.43), nameBlocks: true),
        "kodak_ektachrome_100": EdgeLook(k135: .kodak, k120: .kodak, dx: 382,
                                         ink135: (1, 0.95, 0.92), ink120: (1, 0.95, 0.92)),
        "fujifilm_c200": EdgeLook(k135: .kodak, k120: .kodak, lightNumbers: true, dx: 1550, ink135: (1, 0.77, 0.51)),
        "fujifilm_xtra_400": EdgeLook(k135: .fujiNeg, k120: .fuji, dx: 628,
                                      ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57)),
        "fujifilm_pro_400h": EdgeLook(k135: .fujiNeg, k120: .fuji, code: "EFCDCD", dx: 584,
                                      ink135: (1, 0.78, 0.21), ink120: (1, 0.78, 0.21)),
        // The slides carry a DX number in the table and print no bars: the
        // slide layout has none (`dx` is read only for Kodak's and X-Tra's).
        "fujifilm_provia_100f": EdgeLook(k135: .fujiSlide, k120: .fuji, dx: 557,
                                         ink135: (1, 0.80, 0.32), ink120: (1, 0.65, 0.25)),
        "fujifilm_velvia_100": EdgeLook(k135: .fujiSlide, k120: .fuji, dx: 523,
                                        ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18)),
        // The black-and-white films (the engine's rows of 2026-10-09). One
        // emulsion, so the printer's light is the same in every layer and the
        // marks are grey. Tri-X prints in the regular weight, as C200 does;
        // neither Kodak film carries bars on 135 (none on the strips, and no
        // row in the engine's DX table). Acros II takes the slides' 135 layout
        // and Fujifilm's 120; HP5 Plus has a layout of its own on 135, with
        // the bars, and Kodak's on 120.
        "kodak_tri_x_400": EdgeLook(k135: .kodak, k120: .kodak, lightNumbers: true, ink135: (1, 1, 1), ink120: (1, 1, 1)),
        "kodak_tmax_100": EdgeLook(k135: .kodak, k120: .kodak, ink135: (1, 1, 1), ink120: (1, 1, 1)),
        "fujifilm_neopan_acros_100_ii": EdgeLook(k135: .fujiSlide, k120: .fuji, ink135: (1, 1, 1), ink120: (1, 1, 1)),
        // The observed side is specific to one gauge. The other entry is
        // inactive, even when a client explicitly supplies lettering.
        "ilford_fp4_plus_125": EdgeLook(k135: .fp4, k120: .kodak, ink135: (1, 1, 1), guide: .only135),
        "ilford_delta_400": EdgeLook(k135: .kodak, k120: .delta400, ink120: (1, 1, 1), guide: .only120),
        "ilford_hp5_plus_400": EdgeLook(k135: .ilford, k120: .kodak, dx: 1753, ink135: (1, 1, 1), ink120: (1, 1, 1)),
        "kodak_vision3_250d": EdgeLook(k135: .cine, k120: .kodak, ink135: (0.86, 0.86, 1), ink120: (0.86, 0.86, 1)),
        "kodak_vision3_50d": EdgeLook(k135: .cine, k120: .kodak, ink135: (0.86, 0.86, 1), ink120: (0.86, 0.86, 1)),
        "kodak_vision3_200t": EdgeLook(k135: .cine, k120: .kodak, ink135: (0.86, 0.86, 1), ink120: (0.86, 0.86, 1)),
        "kodak_vision3_500t": EdgeLook(k135: .cine, k120: .kodak, ink135: (0.86, 0.86, 1), ink120: (0.86, 0.86, 1)),
        // CineStill 800T: the engine draws its own
        // layout (`Edge135::CineStill`, `Edge120::CineStill`: the name alone, no bars); the page's
        // nearest is Kodak's without a DX number, in the engine's orange (1, .45, 0).
        "cinestill_800t": EdgeLook(k135: .kodak, k120: .kodak, ink135: (1, 0.45, 0), ink120: (1, 0.45, 0)),
        // FUJIFILM AF3-207U, pp. 18–20, 79. Same family templates and gauges
        // as kEdgeLooks. The printer colours are the family's, not new fits.
        "fujifilm_pro_160s": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .both),
        "fujifilm_pro_160c": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .both),
        "fujifilm_npl_160": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .only120),
        "fujifilm_pro_800z": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .both),
        "fujifilm_superia_reala": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .both),
        "fujifilm_superia_100": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .both),
        "fujifilm_superia_200": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .only135),
        "fujifilm_true_definition_400": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .only135),
        "fujifilm_superia_xtra_800": EdgeLook(k135: .fujiNeg, k120: .fuji, ink135: (1, 0.95, 0.57), ink120: (1, 0.95, 0.57), guide: .only135),
        "fujifilm_neopan_400": EdgeLook(k135: .fujiSlide, k120: .fujiDual, ink135: (1, 1, 1), ink120: (1, 1, 1), guide: .only120),
        "fujifilm_velvia_50": EdgeLook(k135: .fujiSlide, k120: .fujiDual, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .both),
        "fujifilm_velvia_100f": EdgeLook(k135: .fujiSlide, k120: .fuji, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .both),
        "fujifilm_astia_100f": EdgeLook(k135: .fujiSlide, k120: .fuji, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .both),
        "fujifilm_provia_400f": EdgeLook(k135: .fujiSlide, k120: .fujiDual, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .both),
        "fujifilm_64t_type_ii": EdgeLook(k135: .fujiSlide, k120: .fujiDual, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .both),
        "fujifilm_sensia_100": EdgeLook(k135: .fujiSlide, k120: .fuji, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .only135),
        "fujifilm_sensia_200": EdgeLook(k135: .fujiSlide, k120: .fuji, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .only135),
        "fujifilm_sensia_400": EdgeLook(k135: .fujiSlide, k120: .fuji, ink135: (1, 0.89, 0.41), ink120: (1, 0.62, 0.18), guide: .only135),
        // The diagram and table differ for Superia 1600. Retain only stripes.
        "fujifilm_superia_1600": EdgeLook(k135: .fujiNeg, k120: .fuji, print: false),
    ]

    static func of(_ stockID: String) -> EdgeLook { table[stockID] ?? fallback }

    /// Whether this stock's edge carries DX bars on a format: 135 film only,
    /// on Kodak's layout, Fujifilm's negative one and Ilford's, for a stock
    /// with a number.
    func hasDX(on format: FilmEdgeFormat) -> Bool {
        format.isPerforated && dx != nil && (k135 == .kodak || k135 == .fujiNeg || k135 == .ilford)
    }

    /// The code's length, its 31 modules, in millimetres: 12.64–12.78 on
    /// Kodak-made film, 14.1 on X-Tra 400, 13.06 on HP5 Plus.
    var dxLengthMM: Double { k135 == .fujiNeg ? 14.1 : (k135 == .ilford ? 13.06 : 12.7) }

    /// Ilford's bars lie along the top band and read with the film turned half
    /// a turn; everyone else's lie along the bottom one.
    var dxTurned: Bool { k135 == .ilford }

    /// The DX number the bars carry on a format, or nil: no bars.
    func dxNumber(on format: FilmEdgeFormat) -> Int? { hasDX(on: format) ? dx : nil }

    /// Whether the name lies along the far band of a format's film — the one
    /// the layout's `t` runs toward — and not the near one, where Kodak and
    /// Fujifilm print it: Ilford's 135 print, turned half a turn, and the cine
    /// line beside the bottom perforations. Delta 400 has a far-band name on 120.
    func nameOnFarBand(on format: FilmEdgeFormat) -> Bool {
        (format.isPerforated && (k135 == .ilford || k135 == .cine)) || (format.gauge == "120" && k120 == .delta400)
    }

    func ink(on format: FilmEdgeFormat) -> Color {
        let c = format.isPerforated ? ink135 : ink120
        // The print's white is about 200 of 255 on the references.
        return Color(.sRGB, red: c.0 * 0.86, green: c.1 * 0.86, blue: c.2 * 0.86, opacity: 1)
    }
}

/// The gauges the manufacturer made a stock in, ever (the desktop's sourced
/// table, `Tools/gen-catalog.py`). A stock with no record is not ruled out of
/// anything: an unknown is not a no.
enum StockGauges {
    static let table: [String: [String]] = [
        "fujifilm_c200": ["135"],
        "fujifilm_pro_400h": ["135", "120"],
        "fujifilm_provia_100f": ["135", "120"],
        "fujifilm_velvia_100": ["135", "120"],
        "fujifilm_xtra_400": ["135", "120"],
        "kodak_ektachrome_100": ["135", "120"],
        "kodak_ektar_100": ["135", "120"],
        "kodak_gold_200": ["135", "120"],
        "kodak_kodachrome_64": ["135", "120"],
        "kodak_portra_160": ["135", "120"],
        "kodak_portra_400": ["135", "120"],
        "kodak_portra_800": ["135", "120"],
        "kodak_portra_800_push1": ["135", "120"],
        "kodak_portra_800_push2": ["135", "120"],
        // E-190: 135, 120, 220 and long rolls for all four (sheets for three; not a roll gauge)
        "kodak_portra_160nc": ["135", "120"],
        "kodak_portra_160vc": ["135", "120"],
        "kodak_portra_400nc": ["135", "120"],
        "kodak_portra_400vc": ["135", "120"],
        "kodak_ultramax_400": ["135"],
        // The black-and-white films: the engine's rows name a 135 and a 120
        // strip of Tri-X and of T-Max 100; Acros II and HP5 Plus are made in
        // both, and their 120 edge has no reference there (unverified).
        "kodak_tri_x_400": ["135", "120"],
        "kodak_tmax_100": ["135", "120"],
        "fujifilm_neopan_acros_100_ii": ["135", "120"],
        "ilford_hp5_plus_400": ["135", "120"],
        "cinestill_800t": ["135", "120"],
    ]
}

/// The film's own words for the edge print where it prints something other
/// than its name: (135, 120). The desktop's (`filmify` 1.3.3,
/// `Session+FilmEdge.swift`), read off real strips. On the Fujifilm layouts the
/// first word is the maker's mark, and a closing `II` standing as a word is one
/// cell of the names' face. A stock not listed prints its name in capitals.
enum EdgeWords {
    static let table: [String: (k135: String, k120: String)] = [
        "kodak_gold_200": ("KODAK GB 200-7", "KODAK 200"),
        "kodak_portra_800": ("KODAK PORTRA 800-3", "KODAK PORTRA 800"),
        "kodak_portra_800_push1": ("KODAK PORTRA 800-3", "KODAK PORTRA 800"),
        "kodak_portra_800_push2": ("KODAK PORTRA 800-3", "KODAK PORTRA 800"),
        "kodak_ultramax_400": ("KODAK GC 400", "KODAK GC 400"),
        // E-190's codes on 135 (the owner's strip: "KODAK 160NC"); on 120 each film's last code,
        // which the owner's 120 strip carries ("KODAK 160NC-2"): 400NC and 400VC became -3 in 2008.
        "kodak_portra_160nc": ("KODAK 160NC", "KODAK 160NC-2"),
        "kodak_portra_160vc": ("KODAK 160VC", "KODAK 160VC-2"),
        "kodak_portra_400nc": ("KODAK 400NC", "KODAK 400NC-3"),
        "kodak_portra_400vc": ("KODAK 400VC", "KODAK 400VC-3"),
        "kodak_ektachrome_100": ("KODAK E100", "KODAK E100"),
        // Guide designations, only where the diagram matches our renderer.
        // Blank means the other gauge has no verified print in this family.
        "fujifilm_pro_160s": ("PRO 160S", "FUJI PRO160S"),
        "fujifilm_pro_160c": ("PRO 160C", "FUJI PRO160C"),
        "fujifilm_npl_160": ("", "FUJI NPL 160"),
        "fujifilm_pro_800z": ("800", "FUJI PRO 800Z"),
        "fujifilm_superia_reala": ("REALA", "FUJI REALA"),
        "fujifilm_superia_100": ("S-100", "FUJI S-100"),
        "fujifilm_superia_200": ("S-200", ""),
        "fujifilm_true_definition_400": ("TD400", ""),
        "fujifilm_superia_xtra_800": ("S-800", ""),
        "fujifilm_neopan_400": ("", "FUJI NP400PR"),
        "fujifilm_velvia_50": ("FUJI RVP", "FUJI RVP"),
        "fujifilm_velvia_100f": ("FUJI RVP100F", "FUJI RVP100F"),
        "fujifilm_astia_100f": ("FUJI RAP100F", "FUJI RAP100F"),
        "fujifilm_provia_400f": ("FUJI RHPIII", "FUJI RHPIII"),
        "fujifilm_64t_type_ii": ("FUJI RTPII", "FUJI RTPII"),
        "fujifilm_sensia_100": ("FUJI RA", ""),
        "fujifilm_sensia_200": ("FUJI RM", ""),
        "fujifilm_sensia_400": ("FUJI RH", ""),
        "fujifilm_c200": ("FUJI 200", "FUJI 200"),
        "fujifilm_xtra_400": ("S-400", "FUJI S-400"),
        "fujifilm_pro_400h": ("PRO400H", "FUJI PRO400H"),
        "fujifilm_provia_100f": ("FUJI RDPIII", "FUJI RDPIII"),
        "fujifilm_velvia_100": ("RVP100", "FUJI RVP100"),
        "kodak_vision3_50d": ("EASTMAN 5203", "EASTMAN 5203"),
        "kodak_vision3_250d": ("EASTMAN 5207", "EASTMAN 5207"),
        "kodak_vision3_200t": ("EASTMAN 5213", "EASTMAN 5213"),
        "kodak_vision3_500t": ("EASTMAN 5219", "EASTMAN 5219"),
        "kodak_tri_x_400": ("KODAK 400TX", "KODAK 400TX"),
        "kodak_tmax_100": ("KODAK 100TMX", "KODAK 100TMX"),
        "fujifilm_neopan_acros_100_ii": ("FUJI 100 ACROS II", "FUJI 100 ACROS II"),
        "ilford_fp4_plus_125": ("ILFORD FP4 PLUS", ""),
        "ilford_delta_400": ("", "ILFORD DELTA 400 PRO"),
        "ilford_hp5_plus_400": ("ILFORD HP5 PLUS", "ILFORD HP5 PLUS"),
    ]
}

extension FilmEdgeSettings {
    /// "Film 90° · name on the right", for the film that is loaded: where the
    /// turn puts the band its name is printed on. `turnText` says it for a
    /// name on the near band; a film that prints it on the far one (HB5 Plus
    /// on 135, cine) has it on the other side of the picture.
    func turnText(stockID: String) -> String {
        // A cine film prints no name (API-SPEC §24): the line says where its holes are.
        if format.isCine { return L("Film \(Self.turnDegrees(turn)) · \(format.holesSay(turn: turn))") }
        let far = EdgeLook.of(stockID).nameOnFarBand(on: format)
        return L("Film \(Self.turnDegrees(turn)) · \(Self.turnSays(turn + (far ? 2 : 0)))")
    }
}

extension Stock {
    /// The words the film's edge prints: the film's own (`EdgeWords`), or else
    /// its name in capitals, the way a film carries its name. A push is a
    /// processing choice, not another film, so `(Push 1)` is not printed.
    var edgeText: String { edgeText(gauge: "135") }

    /// The same, for a film of this gauge: Gold 200 is "KODAK GB 200-7" on 135
    /// and "KODAK 200" on 120.
    func edgeText(gauge: String) -> String {
        // No print known: nothing to say (`EdgeLook.print`).
        guard edgeLook.prints(on: gauge) else { return "" }
        if let own = EdgeWords.table[id] { return gauge == "120" ? own.k120 : own.k135 }
        var words = name
        if let open = words.firstIndex(of: "(") { words = String(words[..<open]) }
        return words.trimmingCharacters(in: .whitespaces).uppercased()
    }

    var edgeLook: EdgeLook { EdgeLook.of(id) }

    /// Whether this stock was ever made on the film a format runs on. Cine
    /// negative is the same film as 135, loaded into cassettes by hand, so it
    /// is not ruled out of the 135 formats; it carries no DX code. The four
    /// Vision3 stocks are made in 65 mm too and sold cut to 120 (PRD-D §3.2,
    /// `FilmEdgePerforation.cine65Stocks`), where they open with the keyholes
    /// on — on an engine that draws them (`keyholes`); Verita 200D is not.
    func isMade(in format: FilmEdgeFormat, keyholes: Bool = EngineFeatures.offers(.keyholes)) -> Bool {
        // The cine gauges (API-SPEC §24): every film has every one (the owner's decision, 2026-11-12; the app
        // has no record of which stocks were made in Super 8, 16 mm, 35 mm or 65 mm motion-picture film).
        if format.isCine { return true }
        if isCine { return format.gauge == "135" || (keyholes && FilmEdgePerforation.cine65Stocks.contains(id)) }
        guard let gauges = StockGauges.table[id] else { return true }
        return gauges.contains(format.gauge)
    }

    /// "Gold 200: 135 and 120" — the Film step's line beside *Format*; "Vision3 250D: 135 and 120 (65mm)".
    var madeInText: String {
        if isCine, EngineFeatures.offers(.keyholes), FilmEdgePerforation.cine65Stocks.contains(id) {
            return "\(shortName): 135" + L(" and ") + "120 (\(FilmEdgePerforation.filmName))"
        }
        let gauges = isCine ? ["135"] : (StockGauges.table[id] ?? ["135", "120"])
        return "\(shortName): " + gauges.joined(separator: L(" and "))
    }
}
