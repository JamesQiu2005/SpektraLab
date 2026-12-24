//  MacInfoStrip.swift — the line under the picture, one view in all three modes (the owner, 2026-10-27).
//
//  Capture One's line under the viewer: the exposure, the develop's own line ("● Developed · Kodak
//  Portra 400 · Kodak Professional Portra Endura" — the develop column's foot until 2026-10-27), the
//  file's name, and the rating and colour label at the right. It stands under the canvas, the canvas's
//  whole width, in 图库 (under the viewer), 冲洗 and 编辑 alike, so the column keeps no status row.
//  With more than one picture chosen it says how many, and nothing about any one of them.
//
//  Nothing is cut short (the standing rule: no "…"): the parts are measured against the strip's width
//  in the pass that draws it, and what does not fit is left off whole — the exposure's parts first,
//  last part first; then the develop line's parts from its end (the paper, then the film); the name
//  and the rating last of all.

import SwiftUI
import UIKit

struct MacInfoStrip: View {
    /// What the strip says of one picture: a library row's, or a frame's name alone where the picture
    /// is not a row of the library (one opened from elsewhere).
    struct Item {
        var id: MacImage.ID?
        var fileName: String
        var exposure: String?
        var rating = 0
        var colorLabel: MacColorLabel?
        var rated = true
        init(_ image: MacImage) {
            id = image.id; fileName = image.fileName; exposure = image.exposure; rating = image.rating; colorLabel = image.colorLabel
        }
        init(name: String) { fileName = name; rated = false }
    }

    let image: Item?
    /// How many pictures are chosen; above one the strip says so and nothing else.
    let chosen: Int
    /// The develop's line and whether it is working (`DevelopStatus`); nil where there is none to say.
    var status: (text: String, busy: Bool)? = nil
    /// A word that is a button at the develop line's trailing edge (`TextButton`): 修复's **Develop Now** while marks wait
    /// (DESIGN 2.5.0 §1). Nil: none. Left off whole with the line where the strip has no room for it.
    var action: Action? = nil
    struct Action {
        var title: String
        var enabled: Bool
        var id: String
        var run: () -> Void
    }
    @Environment(AppServices.self) private var model

    private var selectedImages: [MacImage] {
        let rows = MacLibraryUI.store(model).images
        let selected = rows.filter { MacLibraryBrowser.shared.selection.contains($0.id) }
        if !selected.isEmpty { return selected }
        return rows.filter { $0.id == image?.id }
    }

    private var metadata: some View {
        HStack(spacing: MacMetric.pt(6)) {
            MacMetadataPicker(field: .rating, images: selectedImages, compact: true)
            MacMetadataPicker(field: .color, images: selectedImages, compact: true)
        }
        .fixedSize()
    }

    static var height: CGFloat { MacMetric.pt(22) }   // 28 until 2026-11-16 (~20 % less, text 12 -> 10)
    #if DEBUG
    /// What the strip was handed and what of it fit, as last drawn (`--masks-check`'s 仅显示蒙版).
    @MainActor static var drawn: (asked: String?, shown: String?, width: CGFloat)?
    /// The line's button as last drawn: its id, and whether it was enabled (`--repair-burst`'s Develop Now); nil, none.
    @MainActor static var drawnAction: (id: String, enabled: Bool)?
    #endif

    private var pad: CGFloat { MacMetric.pt(10) }
    private var gap: CGFloat { MacMetric.pt(14) }
    private static let size: CGFloat = 10

    var body: some View {
        GeometryReader { geo in
            content(width: geo.size.width)
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(height: Self.height)
        .background(Theme.panel)
        .overlay(alignment: .top) { Rectangle().fill(Theme.wall).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac.infostrip")
    }

    /// Develop with Defaults' part at the trailing end (DESIGN 2.5.0 §5), while it runs and until its end is dismissed:
    /// measured first and kept whole — it is the one way to Stop — and the rest fitted in what it leaves.
    /// `compact`: "37 of 212" for "Developing 37 of 212", where the full line would leave 修复's line and its Develop Now no
    /// room (a narrow strip): the two then stand side by side, neither cut.
    @ViewBuilder private func batch(compact: Bool = false) -> some View {
        if MacBatchDevelop.shared.showsInStrip {
            Spacer().frame(width: gap)
            MacBatchDevelopStatus(compact: compact)
        }
    }
    private func batchRoom(compact: Bool = false) -> CGFloat {
        let w = MacBatchDevelopStatus.width(compact: compact)
        return w > 0 ? w + gap : 0
    }

    /// A line's width as the strip draws it.
    static func textWidth(_ s: String, _ weight: UIFont.Weight = .regular) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size / MacMetric.scale, weight: weight)]).width)
    }

    /// What fits of one picture's strip, and whether the batch's part is the compact one.
    private func fitted(_ image: Item, width: CGFloat) -> (Fit, Bool) {
        Self.fitted(image, status: status, action: action?.title, width: width)
    }

    /// The same, for a strip of `width` (a check asks it of widths no window has).
    static func fitted(_ image: Item, status: (text: String, busy: Bool)?, action: String?, width: CGFloat) -> (Fit, Bool) {
        let pad = MacMetric.pt(10), gap = MacMetric.pt(14)
        func room(_ compact: Bool) -> CGFloat {
            let w = MacBatchDevelopStatus.width(compact: compact)
            return w > 0 ? w + gap : 0
        }
        let full = Fit(image: image, status: status, action: action, room: width - pad * 2, gap: gap, trailing: room(false))
        guard action != nil, !full.action, MacBatchDevelop.shared.isRunning else { return (full, false) }
        let fit = Fit(image: image, status: status, action: action, room: width - pad * 2, gap: gap, trailing: room(true))
        if fit.action { return (fit, true) }
        // Narrower still: the rating and label menus give their room (they come back as the strip widens, or the batch
        // ends) before 修复's only way to Develop Now or the batch's only way to Stop is lost.
        var unrated = image
        unrated.rated = false
        return (Fit(image: unrated, status: status, action: action, room: width - pad * 2, gap: gap, trailing: room(true)), true)
    }

    @ViewBuilder private func content(width: CGFloat) -> some View {
        if chosen > 1 {
            HStack {
                // A paste onto the chosen pictures says so here for a while (`MacLibraryActions.notice`), in
                // 冲洗 and 编辑 too, where the sidebar's line is not shown; then the count again. What does
                // not fit is left off whole: the second sentence, then the notice.
                // Develop with Defaults' part is kept whole at the end; the count goes before it is cut, and the batch's
                // part goes compact first (seen cut in a 2-selected Develop window, 2026-11-25).
                let countText = L("\(chosen.formatted()) photos selected")
                let count = Text(countText).font(MacMetric.font(Self.size, .medium))
                    .foregroundStyle(Theme.text).fixedSize()
                let compact = MacBatchDevelop.shared.isRunning
                    && width - pad * 2 - MacMetric.pt(134) - batchRoom() < Self.textWidth(countText, .medium) + gap
                ViewThatFits(in: .horizontal) {
                    if let notice = MacLibraryActions.shared.notice {
                        Text(notice.line).fixedSize().font(MacMetric.font(Self.size)).foregroundStyle(Theme.secondaryText)
                        Text(notice.said).fixedSize().font(MacMetric.font(Self.size)).foregroundStyle(Theme.secondaryText)
                    }
                    count
                    Color.clear.frame(width: 0, height: 0)
                }
                Spacer(minLength: 0)
                metadata
                batch(compact: compact)
            }
            .padding(.horizontal, pad)
        } else if let image {
            let (fit, compact) = fitted(image, width: width)
            #if DEBUG
            let _ = MacInfoStrip.drawn = (status?.text, fit.status, width)
            let _ = MacInfoStrip.drawnAction = fit.action ? action.map { ($0.id, $0.enabled) } : nil
            #endif
            let name = Text(image.fileName).font(MacMetric.font(Self.size, .medium)).foregroundStyle(Theme.text).fixedSize()
            ZStack {
                HStack(spacing: 0) {
                    leading(fit)
                    if fit.name && !fit.centred { name }
                    Spacer(minLength: 0)
                    if fit.rating {
                        metadata
                    }
                    batch(compact: compact)
                }
                // Centred, the name stands in the strip's middle, whatever the two sides hold.
                if fit.name && fit.centred { name }
            }
            .padding(.horizontal, pad)
            .frame(width: width)
        } else {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Text(L("No image selected")).font(MacMetric.font(Self.size)).foregroundStyle(Theme.dim)
                Spacer(minLength: 0)
                batch()
            }
            .padding(.horizontal, pad)
        }
    }

    /// The exposure and the develop's line, as far as they fit.
    @ViewBuilder private func leading(_ fit: Fit) -> some View {
        if !fit.exposure.isEmpty {
            Text(fit.exposure).font(MacMetric.font(Self.size)).foregroundStyle(Theme.secondaryText).fixedSize()
            Spacer().frame(width: gap)
        }
        if let line = fit.status {
            HStack(spacing: MacMetric.pt(5)) {
                Circle().fill(status?.busy == true ? Theme.accent : Theme.secondaryText)
                    .frame(width: MacMetric.pt(6), height: MacMetric.pt(6))
                Text(line).font(MacMetric.font(Self.size)).foregroundStyle(Theme.secondaryText).fixedSize()
                if fit.action, let action {
                    TextButton(title: action.title, color: Theme.accent, font: MacMetric.font(Self.size, .medium), action: action.run)
                        .fixedSize()
                        .frame(height: MacInfoStrip.height)
                        .padding(.leading, MacMetric.pt(3))
                        .disabled(!action.enabled)
                        .opacity(action.enabled ? 1 : Theme.disabledOpacity)
                        .accessibilityIdentifier(action.id)
                }
            }
            Spacer().frame(width: gap)
        }
    }

    /// What fits, measured as it is drawn (`UIFont` at the font's size in the page's own points).
    struct Fit {
        var exposure = ""
        var status: String?
        var rating = true
        var centred = false
        var name = true
        /// The line's button is drawn (it goes with the line, and before any of the line's parts).
        var action = false

        @MainActor
        init(image: Item, status line: (text: String, busy: Bool)?, action title: String? = nil, room: CGFloat, gap: CGFloat,
             trailing: CGFloat = 0) {
            let size = MacInfoStrip.size / MacMetric.scale
            func w(_ s: String, _ weight: UIFont.Weight = .regular) -> CGFloat {
                ceil((s as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight)]).width)
            }
            let name = w(image.fileName, .medium)
            // Both menus stay present, including a neutral swatch for No Label. Reserve their hit
            // areas before secondary text so a narrow canvas cannot hide its metadata controls.
            let rated = MacMetric.pt(134)
            let dot = MacMetric.pt(6) + MacMetric.pt(5)
            rating = image.rated
            // Develop with Defaults' part (`trailing`) is reserved before anything: it is kept whole.
            var left = room - (rating ? rated + gap : 0) - trailing
            // A line with a button of its own (修复's "3 repairs not developed yet · Develop Now") is the one way to what
            // it offers: it comes before the file's name, whole with its button or not at all.
            var statusW: CGFloat = 0
            if let title, let text = line?.text {
                let both = dot + w(text) + MacMetric.pt(3) + w(title, .medium) + gap
                if both <= left { status = text; statusW = both; action = true; left -= both }
            }
            if name + gap <= left { left -= name + gap } else { self.name = false }
            // The develop's line, whole or from its end, then the exposure in what is left.
            let parts = line.map { $0.text.components(separatedBy: Fmt.dot) } ?? []
            var tries = stride(from: parts.count, through: 1, by: -1).map { parts.prefix($0).joined(separator: Fmt.dot) }
            // Film simulation off (DESIGN 2.5.0 §9): "No Film Simulation" stands where the pair's name would and is what the
            // line is there to say, so it is kept and the words before it go first. Cut from its end, the line read "From
            // the camera's picture" alone in a strip of 461 pt (measured 2026-11-25, `--film-off-check`).
            // What prints on the film all the same ("Film edge on") stands after it, and goes before it does.
            if let at = parts.firstIndex(of: L("No Film Simulation")), at > 0 {
                tries = [tries[0]] + stride(from: parts.count, to: at, by: -1).map { parts[at..<$0].joined(separator: Fmt.dot) }
            }
            for s in tries where !action {
                let sw = dot + w(s) + gap
                if sw <= left { status = s; statusW = sw; left -= sw; break }
            }
            let exp = (image.exposure ?? "").components(separatedBy: " · ").filter { !$0.isEmpty }
            var expW: CGFloat = 0
            for n in stride(from: exp.count, through: 1, by: -1) {
                let s = exp.prefix(n).joined(separator: " · ")
                let ew = w(s) + gap
                if ew <= left { exposure = s; expW = ew; break }
            }
            // The name in the middle where the left side's parts leave it room to be.
            let side = (room - name) / 2
            centred = statusW + expW <= side - gap / 2 && (rating ? rated : 0) + trailing <= side
        }
    }
}
