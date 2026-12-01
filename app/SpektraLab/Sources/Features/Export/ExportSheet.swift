//  ExportSheet.swift — the rows of an export's settings: Format, Colour, and the words
//  for a size. The Mac's Export page (`MacExportPage`) and Settings' recipes are made of them.

import SwiftUI

extension ExportRecipe {
    /// What an export opens with, from the last recipe: a preview-size recipe opens at 12 MP.
    static func opening(_ last: ExportRecipe) -> ExportRecipe {
        var r = last
        if r.size == .preview { r.size = .megapixels(ExportRecipe.twelveMegapixels) }
        return r
    }
}

// MARK: - the box's rows

/// One row of the grouped box: its label at the leading edge, its control at
/// the trailing one, and the line under it when there is one.
struct ExportRow<Control: View>: View {
    let label: String
    let height: CGFloat
    var sub: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        DrawnBand(height: height) {
            DrawnText(label, 14, .semibold).leading(14).baseline(25)
            control().trailingInset(14).top(9)
            if let sub {
                DrawnText(sub, 11.5, .medium, Theme.dim).trailingInset(14).baseline(54)
            }
        }
    }
}

private extension View {
    /// The hairline under a row, on the row's edge, as `sep` draws it.
    func separated() -> some View {
        overlay(alignment: .bottom) { RowSeparator(leading: 14).offset(y: 0.5) }
    }
}

struct FormatSwitch: View {
    @Binding var recipe: ExportRecipe
    var body: some View {
        // Four containers where the drawing has three: 58 pt a segment keeps the switch
        // inside the row beside its label.
        SegmentedSwitch(options: ExportRecipe.Format.allCases, selection: $recipe.format, title: \.rawValue, segmentWidth: 58)
    }
}

/// Colour: the space the file's numbers are in, and the profile it carries.
/// A menu, as Quality is: four spaces named in full.
struct ColourRow: View {
    @Binding var recipe: ExportRecipe

    var body: some View {
        Menu {
            ForEach(ExportRecipe.Colour.allCases, id: \.self) { colour in
                Button {
                    recipe.colour = colour
                } label: {
                    if colour == recipe.colour { Label(colour.fullName, systemImage: "checkmark") } else { Text(colour.fullName) }
                }
            }
        } label: {
            DrawnBand(height: 46) {
                DrawnText(L("Colour"), 14, .semibold).leading(14).baseline(29)
                DrawnText(recipe.colour.fullName, 14, .medium, Theme.secondaryText).trailingInset(30).baseline(29)
                Chevron().trailingInset(19).centreY(24)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(PressStyle(scale: 1))
        .menuIndicator(.hidden)
        .accessibilityLabel(L("Colour, \(recipe.colour.fullName)"))
    }
}

// Quality is a slider now, between Format and Size (`QualitySliderRow`, ExportNaming.swift; 2026-11-11).

/// How the export sheets say a size in words.
enum ExportWords {
    /// "full size", "12 MP", "2,048 px long edge", "1,080 px short edge",
    /// "preview size"; a size held under what was asked says what held it —
    /// the device's memory — never "full".
    static func size(_ size: ExportRecipe.Size, capped: Double?, limit: ExportService.Limit? = nil) -> String {
        if let capped, size != .preview {
            return L("\(Int(capped)) MP, this Mac's limit")
        }
        switch size {
        case .full: return L("full size")
        case .megapixels(let mp): return "\(Int(mp)) MP"
        case .longEdge(let e): return L("\(Fmt.thousands(e)) px long edge")
        case .shortEdge(let e): return L("\(Fmt.thousands(e)) px short edge")
        case .preview: return L("preview size")
        case .print(let p): return L("a print of \(measures(p))")
        }
    }

    /// The Size row's value: "Full", "12 MP", "2,048 px long", "1,080 px short", "25.4 × 20.3 cm".
    static func short(_ size: ExportRecipe.Size) -> String {
        switch size {
        case .full: return L("Full")
        case .megapixels(let mp): return "\(Int(mp)) MP"
        case .longEdge(let e): return L("\(Fmt.thousands(e)) px long")
        case .shortEdge(let e): return L("\(Fmt.thousands(e)) px short")
        case .preview: return L("Preview")
        case .print(let p): return measures(p)
        }
    }

    /// The Size row's value with the file's tag (DESIGN 2.5.0 §8.1): "25.4 × 20.3 cm · 300 PPI", "Long edge 4,096 px ·
    /// 300 PPI"; with no tag, `short(_:)`.
    static func short(_ recipe: ExportRecipe) -> String {
        guard let ppi = recipe.resolutionInEffect else { return short(recipe.size) }
        let size: String = switch recipe.size {
        case .longEdge(let e): L("Long edge \(Fmt.thousands(e)) px")
        case .shortEdge(let e): L("Short edge \(Fmt.thousands(e)) px")
        default: short(recipe.size)
        }
        return size + " · " + ppiText(ppi)
    }

    /// "300 PPI".
    static func ppiText(_ ppi: Int) -> String { L("\(Fmt.thousands(ppi)) PPI") }

    /// A print's measures in their unit: "25.4 × 20.3 cm", "10 × 8 in", "25.4 cm wide", "8 in tall"; none, "no size".
    static func measures(_ p: PrintSize) -> String {
        switch (p.widthMM, p.heightMM) {
        case (let w?, let h?): return L("\(PrintMeasure.text(w, p.unit)) × \(PrintMeasure.text(h, p.unit)) \(p.unit.title)")
        case (let w?, nil): return L("\(PrintMeasure.text(w, p.unit)) \(p.unit.title) wide")
        case (nil, let h?): return L("\(PrintMeasure.text(h, p.unit)) \(p.unit.title) tall")
        case (nil, nil): return L("no size")
        }
    }

    /// Print size's line for one frame, made of its export's plan (DESIGN 2.5.0 §8.1): "Fits inside 25.4 × 20.3 cm at
    /// 300 PPI: 3,000 × 2,000 px · 6.0 MP"; with fewer pixels than the measures ask, what the file is and prints at:
    /// "The original is smaller: 2,400 × 1,600 px prints 25.4 × 16.9 cm at 240 PPI."
    static func printLine(_ plan: ExportPlan, box: PrintSize) -> String {
        let out = plan.output
        guard let r = plan.resolution else { return L("\(out.text) px") }
        if r.isLower {
            let printed = printed(r.printedWidthMM, r.printedHeightMM, box.unit)
            return plan.isCapped
                ? L("This Mac's limit: \(out.text) px prints \(printed) at \(ppiText(r.ppi)).")
                : L("The original is smaller: \(out.text) px prints \(printed) at \(ppiText(r.ppi)).")
        }
        let made = L("\(out.text) px") + " · " + Fmt.megapixels(out.megapixels)
        if box.widthMM != nil, box.heightMM != nil {
            return L("Fits inside \(measures(box)) at \(ppiText(r.ppi)): \(made)")
        }
        return L("\(measures(box)) at \(ppiText(r.ppi)): \(made)")
    }

    /// Print size's line for several frames: "Each frame fits inside 25.4 × 20.3 cm at 300 PPI, never enlarged".
    static func printEach(_ box: PrintSize, ppi: Int) -> String {
        box.widthMM != nil && box.heightMM != nil
            ? L("Each frame fits inside \(measures(box)) at \(ppiText(ppi)), never enlarged")
            : L("Each frame \(measures(box)) at \(ppiText(ppi)), never enlarged")
    }

    /// Resolution's line for one frame: "8,256 × 5,504 px prints 69.9 × 46.6 cm at 300 PPI".
    static func prints(_ plan: ExportPlan, unit: PrintSize.Unit) -> String {
        guard let r = plan.resolution else { return L("The file carries no resolution, as before.") }
        return L("\(plan.output.text) px prints \(printed(r.printedWidthMM, r.printedHeightMM, unit)) at \(ppiText(r.ppi))")
    }

    /// Millimetres in a unit, with the unit: "25.4 × 16.9 cm".
    static func printed(_ widthMM: Double, _ heightMM: Double, _ unit: PrintSize.Unit) -> String {
        L("\(PrintMeasure.text(widthMM, unit, places: 1)) × \(PrintMeasure.text(heightMM, unit, places: 1)) \(unit.title)")
    }
}

/// Apple's share sheet, with the files the export wrote.
struct SystemShareSheet: UIViewControllerRepresentable {
    let items: [URL]
    /// A share ran to its end. Not called when the sheet is only closed.
    var shared: () -> Void = {}
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        let shared = self.shared
        sheet.completionWithItemsHandler = { _, completed, _, _ in if completed { shared() } }
        return sheet
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
