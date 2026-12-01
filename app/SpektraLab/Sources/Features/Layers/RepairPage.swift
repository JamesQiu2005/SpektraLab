//  RepairPage.swift — 修复 on the page: a repair layer's row in the 图层 panel, its menu, its own page in the column (the
//  same in 冲洗 and 编辑), and its stage over the picture.
//
//  **The page** (Capture One's heal layer, Lightroom's Remove panel, to the owner's two tools only): 除尘 · 除划痕, a
//  segmented pair; under the one picked, **自动查找** with its **灵敏度** (0-100, 50 by default) and how many it found (and
//  whether the cap cut it), then **大小** for work by hand; **显示轮廓** to see the picture without the outlines; the repair
//  picked on the canvas and 删除; 删除图层. While a find runs its button says so with a spinner and the page stays usable.
//
//  **The stage**: every repair of the picked layer outlined on the picture — a ring for a spot, the band for a line —
//  dark under light so it shows on any ground, the picked one in the accent. A click on a ring or a band picks it; a click
//  elsewhere with 除尘 adds a spot of 大小 there; a drag with 除划痕 lays a line along it. ⌫ deletes the picked repair
//  (`PadDevelopPage`). Every act one step of Undo (`RepairActs`).

import SwiftUI
import UIKit

// MARK: - the row

struct RepairLayerRowView: View {
    let row: LayerRow
    let layer: RepairLayer
    let picked: Bool
    let session: OpenFrameSession
    @State private var hovering = false

    private var off: Bool { !layer.on }
    private var ink: Color { picked ? Theme.onSelection : Theme.text }

    var body: some View {
        HStack(spacing: 0) {
            Button { session.setRepairOn(layer.id, !layer.on) } label: {
                Image(systemName: off ? "eye.slash" : "eye").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(picked ? Theme.onSelection.opacity(off ? 0.45 : 0.8) : Theme.secondaryText.opacity(off ? 0.6 : 0.75))
                    .frame(width: 20, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Show Layer"))
            .accessibilityLabel(L("Show Layer"))
            .accessibilityValue(layer.on ? L("on") : L("off"))
            .accessibilityAddTraits(.isToggle)
            .accessibilityIdentifier("layers.eye." + row.key)
            ZStack {
                (picked ? Theme.onSelection.opacity(0.12) : Theme.card)
                Image(systemName: "bandage").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(picked ? Theme.onSelection : Theme.secondaryText)
            }
            .frame(width: 30, height: 20)
            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            .opacity(off && !picked ? Theme.disabledOpacity : 1)
            .padding(.leading, 6)
            Text(row.name)
                .font(Theme.Font.ui(13, picked ? .semibold : .medium))
                .foregroundStyle(ink)
                .opacity(off && !picked ? Theme.disabledOpacity : 1)
                .lineLimit(1)
                .padding(.leading, 10)
            Spacer(minLength: 8)
            HStack(spacing: 10) {
                if row.marked {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.accent)
                        .help(L("The lens correction changed after these repairs were made"))
                        .accessibilityHidden(true)
                }
                Text("\(layer.count)").font(Theme.Font.ui(12, .medium).monospacedDigit())
                    .foregroundStyle(picked ? Theme.onSelection.opacity(0.75) : Theme.dim).lineLimit(1)
            }
            .opacity(off && !picked ? Theme.disabledOpacity : 1)
        }
        .padding(.leading, 6).padding(.trailing, 10)
        .frame(height: 28)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(picked ? Theme.selection : hovering ? Theme.card.opacity(0.5) : .clear)
        }
        .contentShape(Rectangle())
        .onTapGesture { session.pick(row: row.pick) }
        .onHover { hovering = $0 }
        .padding(.horizontal, 6)
        .frame(height: LayerRules.Metric.row)
        .contextMenu { RepairLayerMenu(session: session, layer: layer) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.name)
        .accessibilityValue(L("\(layer.count) repairs, \(layer.on ? L("on") : L("off"))"))
        .accessibilityAddTraits(picked ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default) { session.pick(row: row.pick) }
        .accessibilityIdentifier("layers.row." + row.key)
    }
}

/// A repair row's menu: the secondary click's and the head's ⋯ with the row picked.
struct RepairLayerMenu: View {
    let session: OpenFrameSession
    let layer: RepairLayer

    var body: some View {
        Button { session.setRepairOn(layer.id, !layer.on) } label: {
            Label(layer.on ? L("Hide Layer") : L("Show Layer"), systemImage: layer.on ? "eye.slash" : "eye")
        }
        if session.repairLayerMarked(layer) {
            Button { session.changeRepairLayer(layer.id) { $0.madeOn = MaskMadeOn(lensCorrection: session.edit.decode.lensCorrection, lensWord: session.lensWord) } } label: {
                Label(L("Keep As Is"), systemImage: "checkmark")
            }
        }
        Divider()
        Button(role: .destructive) { session.removeRepairLayer(layer.id) } label: { Label(L("Delete Layer"), systemImage: "trash") }
    }
}

extension OpenFrameSession {
    /// The geometry mark (`MaskMadeOn`): 镜头校正 is not what the repairs were placed on.
    func repairLayerMarked(_ layer: RepairLayer) -> Bool {
        layer.count > 0 && !layer.madeOn.matches(lensCorrection: edit.decode.lensCorrection, lensWord: lensWord)
    }
}

// MARK: - the page

struct RepairPage: View {
    let session: OpenFrameSession
    let layer: RepairLayer
    let source: PixelSize
    private var tools: RepairTools { .shared }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                toolPicker
                FoldRule()
                if tools.tool == .dust { finder(.dust) } else { finder(.scratches) }
                FoldRule()
                size
                FoldRule()
                outlines
                if session.repairLayerMarked(layer) {
                    FoldRule()
                    note(L("The lens correction changed after these repairs were made: they are where they were placed."))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
                FoldRule()
                VStack(spacing: 8) {
                    CapsuleButton(title: L("Delete Repair"), primary: false, height: 30) { session.deleteSelectedRepair() }
                        .disabled(session.repairSelection == nil)
                        .opacity(session.repairSelection == nil ? Theme.disabledOpacity : 1)
                        .accessibilityIdentifier("layers.page.repair.deleteRepair")
                    CapsuleButton(title: L("Delete Layer"), primary: false, height: 30) { session.removeRepairLayer(layer.id) }
                        .accessibilityIdentifier("layers.page.repair.delete")
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("layers.page")
    }

    private func note(_ text: String) -> some View {
        Text(text).font(Theme.Font.ui(11.5, .regular)).foregroundStyle(Theme.dim)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 除尘 · 除划痕

    private var toolPicker: some View {
        HStack(spacing: 8) {
            ForEach(RepairTools.Tool.allCases, id: \.self) { t in
                let on = tools.tool == t
                Button { tools.tool = t } label: {
                    HStack(spacing: 6) {
                        Image(systemName: t == .dust ? "circle.dotted" : "scribble").font(.system(size: 12, weight: .medium))
                        Text(t == .dust ? L("Dust") : L("Scratches")).font(Theme.Font.ui(13, .medium)).lineLimit(1)
                    }
                    .foregroundStyle(on ? Theme.onSelection : Theme.text)
                    .frame(maxWidth: .infinity).frame(height: 28)
                    .background(on ? Theme.selection : Theme.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(PressStyle())
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("layers.page.repair.tool." + t.rawValue)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    // MARK: 自动查找 and 灵敏度

    private func finder(_ kind: RepairTools.Tool) -> some View {
        let finding = tools.finding == kind
        let found = kind == .dust ? layer.dust : layer.scratches
        let count = kind == .dust ? layer.spots.filter(\.found).count : layer.lines.filter(\.found).count
        let hand = kind == .dust ? layer.spots.filter { !$0.found }.count : layer.lines.filter { !$0.found }.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { session.findRepairs(kind) } label: {
                    HStack(spacing: 6) {
                        if finding { ProgressView().controlSize(.small) } else {
                            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .medium))
                        }
                        Text(finding ? L("Finding") : L("Find Automatically")).font(Theme.Font.ui(13, .medium)).lineLimit(1)
                    }
                    .foregroundStyle(Theme.text)
                    .frame(maxWidth: .infinity).frame(height: 28)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(PressStyle())
                .disabled(tools.finding != nil)
                .accessibilityIdentifier("layers.page.repair.find")
            }
            sensitivity(kind)
            Text(found.map { f in
                (kind == .dust ? L("\(count) dust spots") : L("\(count) scratches")) + Fmt.dot + L("\(hand) by hand")
                    + (f.capped ? Fmt.dot + L("the clearest kept") : "")
            } ?? (kind == .dust ? L("\(hand) dust spots by hand") : L("\(hand) scratches by hand")))
                .font(Theme.Font.ui(12, .medium).monospacedDigit()).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("layers.page.repair.count")
            if let n = tools.note { note(n).accessibilityIdentifier("layers.page.repair.note") }
            note(kind == .dust ? L("Click a spot on the picture to add it; click a ring to pick it.")
                               : L("Drag along a scratch to add it; click one to pick it."))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func sensitivity(_ kind: RepairTools.Tool) -> some View {
        let value = kind == .dust ? tools.dustSensitivity : tools.scratchSensitivity
        func set(_ v: Double) { if kind == .dust { tools.dustSensitivity = v } else { tools.scratchSensitivity = v } }
        return HStack(alignment: .center, spacing: 8) {
            Text(L("Sensitivity")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                .fixedSize()
                .frame(minWidth: 64, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { set(50) }
            SliderTrack(value: Binding(get: { value }, set: { set($0) }), range: 0...100, rest: 50, step: 1, detentAtRest: true,
                        onEditingChanged: { _ in })
                .frame(height: 28)
            SliderField(shown: "\(Int(value.rounded()))", width: 62, parse: { SliderField.number(from: $0) },
                        commit: { set($0.clamped(to: 0...100)) })
        }
        .frame(height: 36)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Sensitivity"))
        .accessibilityValue("\(Int(value.rounded()))")
        .accessibilityAdjustableAction { d in set((value + (d == .increment ? 5 : -5)).clamped(to: 0...100)) }
        .accessibilityIdentifier("layers.page.repair.sensitivity")
    }

    // MARK: 大小

    private var size: some View {
        let dust = tools.tool == .dust
        let long = Double(max(source.width, source.height, 1))
        let value = dust ? tools.dustSize : tools.scratchSize
        let range = dust ? RepairTools.dustSizes : RepairTools.scratchSizes
        func set(_ v: Double) { if dust { tools.dustSize = v } else { tools.scratchSize = v } }
        // Shown in pixels of the photograph: a spot's radius, a line's half width.
        let px = Int((value * long).rounded())
        return HStack(alignment: .center, spacing: 8) {
            Text(L("Size")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                .fixedSize()
                .frame(minWidth: 64, alignment: .leading)
            SliderTrack(value: Binding(get: { log(value) }, set: { set(exp($0)) }),
                        range: log(range.lowerBound)...log(range.upperBound), rest: log(dust ? 0.004 : 0.0015), step: 0.01,
                        detentAtRest: false, onEditingChanged: { _ in })
                .frame(height: 28)
            SliderField(shown: "\(px) px", width: 62,
                        parse: { SliderField.number(from: $0.replacingOccurrences(of: "px", with: "")).map { $0 / long } },
                        commit: { set($0.clamped(to: range)) })
        }
        .padding(.horizontal, 16).frame(height: 48)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Size"))
        .accessibilityValue("\(px) px")
        .accessibilityIdentifier("layers.page.repair.size")
    }

    private var outlines: some View {
        Toggle(isOn: Binding(get: { tools.outlines }, set: { tools.outlines = $0 })) {
            Text(L("Show Outlines")).font(Theme.Font.ui(13, .medium)).foregroundStyle(Theme.text).lineLimit(1)
        }
        .toggleStyle(.switch).controlSize(.small)
        .padding(.horizontal, 16).frame(height: 40)
        .accessibilityIdentifier("layers.page.repair.outlines")
    }
}

// MARK: - the stage over the picture

struct RepairStage: View {
    let session: OpenFrameSession
    let source: PixelSize
    let shown: CGRect
    let area: CGSize
    let toS: MaskMatrix
    @State private var trail: [CGPoint] = []
    private var tools: RepairTools { .shared }
    private var metric: MaskMetric { MaskMetric(source: source) }

    func toSource(_ q: CGPoint) -> MaskPoint {
        let n = CGPoint(x: (q.x - shown.minX) / max(shown.width, 1), y: (q.y - shown.minY) / max(shown.height, 1))
        let s = toS.apply(n)
        return MaskPoint(Double(s.x), Double(s.y))
    }

    func toView(_ s: MaskPoint) -> CGPoint {
        let n = toS.inverted.apply(CGPoint(x: s.x, y: s.y))
        return CGPoint(x: shown.minX + n.x * shown.width, y: shown.minY + n.y * shown.height)
    }

    /// View points per metric unit about `s`.
    func viewPerMetric(at s: MaskPoint) -> CGFloat {
        let p = metric.metric(s), o = toView(metric.source(p))
        let ex = toView(metric.source(CGPoint(x: p.x + 0.01, y: p.y))), ey = toView(metric.source(CGPoint(x: p.x, y: p.y + 0.01)))
        return (hypot(ex.x - o.x, ex.y - o.y) + hypot(ey.x - o.x, ey.y - o.y)) / 2 / 0.01
    }

    /// The repair under the view point `p`: a ring's inside (or 4 points round it), a band's.
    func hit(_ p: CGPoint, in layer: RepairLayer) -> UUID? {
        for s in layer.spots.reversed() {
            let c = toView(s.centre), r = viewPerMetric(at: s.centre) * s.radius
            if hypot(p.x - c.x, p.y - c.y) <= r + 4 { return s.id }
        }
        for l in layer.lines.reversed() {
            let pts = l.unpacked
            guard let first = pts.first else { continue }
            let r = viewPerMetric(at: first) * l.radius + 4
            let v = pts.map(toView)
            for i in 0..<max(v.count - 1, 0) {
                let a = v[i], b = v[i + 1], abx = b.x - a.x, aby = b.y - a.y, l2 = abx * abx + aby * aby
                let t = l2 > 0 ? min(max(((p.x - a.x) * abx + (p.y - a.y) * aby) / l2, 0), 1) : 0
                if hypot(p.x - (a.x + t * abx), p.y - (a.y + t * aby)) <= r { return l.id }
            }
        }
        return nil
    }

    var body: some View {
        let layer = session.pickedRepairLayer
        ZStack(alignment: .topLeading) {
            if let layer, tools.outlines {
                Canvas { ctx, _ in draw(layer, into: &ctx) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            if trail.count > 1 {
                Path { p in p.addLines(trail) }
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .allowsHitTesting(false)
            }
            Color.clear
                .frame(width: shown.width, height: shown.height)
                .contentShape(Rectangle())
                .position(x: shown.midX, y: shown.midY)
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("repair.stage"))
                    .onChanged { g in
                        guard tools.tool == .scratches, hypot(g.translation.width, g.translation.height) > 4 else { return }
                        if trail.isEmpty { trail = [g.startLocation] }
                        if let last = trail.last, hypot(g.location.x - last.x, g.location.y - last.y) >= 4 { trail.append(g.location) }
                    }
                    .onEnded { g in
                        defer { trail = [] }
                        guard let layer = session.pickedRepairLayer else { return }
                        let moved = hypot(g.translation.width, g.translation.height) > 4
                        if !moved {
                            if let id = hit(g.location, in: layer) { session.repairSelection = id; return }
                            session.repairSelection = nil
                            if tools.tool == .dust, shown.contains(g.location) { session.addRepair(spot: toSource(g.location)) }
                            return
                        }
                        guard tools.tool == .scratches, trail.count >= 2 else { return }
                        // At most 64 points along it, evenly picked.
                        var pts = trail + [g.location]
                        if pts.count > 64 { let k = Double(pts.count - 1) / 63; pts = (0..<64).map { pts[Int((Double($0) * k).rounded())] } }
                        session.addRepair(line: pts.map(toSource))
                    })
                .accessibilityLabel(L("Repairs on the picture"))
                .accessibilityIdentifier("repair.canvas")
        }
        .coordinateSpace(name: "repair.stage")
        .frame(width: area.width, height: area.height)
        .onHover { inside in if inside { MacCursor.arrow() } }
    }

    private func draw(_ layer: RepairLayer, into ctx: inout GraphicsContext) {
        let picked = session.repairSelection
        func stroke(_ path: Path, selected: Bool) {
            // Dark under light: a ring shows on a white sky and in a black shadow alike.
            ctx.stroke(path, with: .color(.black.opacity(0.6)), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            ctx.stroke(path, with: .color(selected ? Theme.accent : .white.opacity(0.9)),
                       style: StrokeStyle(lineWidth: selected ? 2 : 1.25, lineCap: .round, lineJoin: .round))
        }
        for s in layer.spots {
            let c = toView(s.centre), r = max(viewPerMetric(at: s.centre) * s.radius, 3)
            stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), selected: s.id == picked)
        }
        for l in layer.lines {
            let pts = l.unpacked
            guard let first = pts.first, pts.count > 1 else { continue }
            let v = pts.map(toView)
            let r = max(viewPerMetric(at: first) * l.radius, 2)
            // The band's two edges and its ends: the line stroked wide, then the inside of it cleared.
            let band = Path { p in p.addLines(v) }.strokedPath(StrokeStyle(lineWidth: 2 * r, lineCap: .round, lineJoin: .round))
            stroke(band, selected: l.id == picked)
        }
    }
}
