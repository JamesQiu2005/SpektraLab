//  RepairPage.swift — 修复 on the page: a repair layer's row in the 图层 panel, its menu, its own page in the column (the
//  same in 冲洗 and 编辑), and its stage over the picture.
//
//  **The page** (Capture One's heal layer, Lightroom's Remove panel, to the owner's tools only) is the layer's values and
//  no tool (DESIGN 2.5.0 §15, 2026-12-23: 修复 and 仿制 are the 图层 card's tools, and 除尘 | 除划痕 — 圆点 | 笔画 for a clone —
//  the card's strip under the rows, `RepairShapeRow`). For a heal, **自动查找** with its **灵敏度** (0-100, 50 by default)
//  and how many it found (and whether the cap cut it) — the finder makes heals only, of the kind the strip says —; then
//  **大小**, and for a clone **羽化** and **不透明度**, each the picked repair's where one is picked and the next one's either
//  way; **显示轮廓** to see the picture without the outlines; and only while a repair is picked on the picture, its own
//  block: **修复 | 仿制** (its kind, one step), its source, 删除; last 删除图层. While a find runs its button says so with a
//  spinner and the page stays usable.
//
//  The stage over the picture is `RepairStage.swift`'s. ⌫ deletes the picked repair (`PadDevelopPage`). Every act one step
//  of Undo (`RepairActs`).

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
            LayerRowMenu(picked: picked) { RepairLayerMenu(session: session, layer: layer) }
                .padding(.leading, 4)
        }
        .padding(.leading, 6).padding(.trailing, 4)
        .frame(height: 28)
        .background { LayerRowGround(picked: picked, hovering: hovering) }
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
    private var picked: (any RepairMark)? { session.pickedRepair }
    /// The kind the page shows: the picked repair's, else the next one's.
    private var mode: RepairMode { picked?.mode ?? tools.mode }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 0) {
                if mode == .clone { cloning } else if tools.tool == .dust { finder(.dust) } else { finder(.scratches) }
                FoldRule()
                size
                if mode == .clone {
                    percent(L("Feather"), value: picked?.feather ?? tools.feather, rest: RepairDefaults.feather, id: "feather") { v in
                        tools.feather = v
                        session.changePickedRepair { $0.feather = v }
                    }
                    percent(L("Opacity"), value: picked?.opacity ?? tools.opacity, rest: RepairDefaults.opacity, id: "opacity") { v in
                        tools.opacity = v
                        session.changePickedRepair { $0.opacity = v }
                    }
                }
                FoldRule()
                outlines
                if session.repairLayerMarked(layer) {
                    FoldRule()
                    note(L("The lens correction changed after these repairs were made: they are where they were placed."))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                }
                // The picked repair's own block, only while one is picked on the picture (it stood greyed before).
                if picked != nil {
                    FoldRule()
                    VStack(spacing: 8) {
                        kindPicker
                        sourceButton
                        LayerButton(title: L("Delete Repair")) { session.deleteSelectedRepair() }
                            .accessibilityIdentifier("layers.page.repair.deleteRepair")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                }
                FoldRule()
                LayerButton(title: L("Delete Layer")) { session.removeRepairLayer(layer.id) }
                    .accessibilityIdentifier("layers.page.repair.delete")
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

    // MARK: the picked repair's own

    /// **修复 | 仿制 for the picked repair** (DESIGN 2.5.0 §15): where a repair that is made changes its kind, one step
    /// (`setRepairMode`: the tool row follows). The kind of the next repair is the tool row's.
    private var kindPicker: some View {
        HStack(spacing: 8) {
            Text(L("Kind of repair")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: 8)
            SegmentedSwitch(options: RepairMode.allCases, selection: Binding(get: { mode }, set: { session.setRepairMode($0) }),
                            title: { $0 == .heal ? L("Heal") : L("Clone") }, segmentWidth: 72, height: LayerButton.height, track: Theme.card)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L("Kind of repair"))
                .accessibilityIdentifier("layers.page.repair.kind")
        }
        .frame(height: LayerButton.height)
    }

    /// Where the picked repair takes its pixels from: chosen again, or — a heal filled from its edge — given a donor to drag.
    private var sourceButton: some View {
        let none = picked != nil && picked?.shift == nil
        return LayerButton(title: none ? L("Set Source by Hand") : L("Choose Source Automatically")) {
            if none { session.setRepairSourceBeside() } else { session.chooseRepairSource() }
        }
        .disabled(tools.placing)
        .accessibilityIdentifier("layers.page.repair.source")
    }

    /// 仿制's own block, where a heal has its finder: how many clones the layer holds, and what to do on the picture.
    private var cloning: some View {
        let n = layer.spots.filter { $0.mode == .clone }.count + layer.lines.filter { $0.mode == .clone }.count
        return VStack(alignment: .leading, spacing: 8) {
            Text(n == 1 ? L("1 clone") : L("\(n) clones"))
                .font(Theme.Font.ui(12, .medium).monospacedDigit()).foregroundStyle(Theme.secondaryText)
                .accessibilityIdentifier("layers.page.repair.clones")
            if let said = tools.note { note(said).accessibilityIdentifier("layers.page.repair.note") }
            note(tools.tool == .dust ? L("Click where the copy goes, then drag its source to what it copies.")
                                     : L("Drag along what the copy covers, then drag its source to what it copies."))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    // MARK: 自动查找 and 灵敏度

    private func finder(_ kind: RepairTools.Tool) -> some View {
        let finding = tools.finding == kind
        let found = kind == .dust ? layer.dust : layer.scratches
        let count = kind == .dust ? layer.spots.filter(\.found).count : layer.lines.filter(\.found).count
        let hand = kind == .dust ? layer.spots.filter { !$0.found }.count : layer.lines.filter { !$0.found }.count
        return VStack(alignment: .leading, spacing: 8) {
            LayerButton(title: finding ? L("Finding") : L("Find Automatically"), symbol: "wand.and.stars", busy: finding) {
                session.findRepairs(kind)
            }
            .disabled(tools.finding != nil)
            .accessibilityIdentifier("layers.page.repair.find")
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
            if picked != nil { note(L("Drag the picked repair, or its source, to move it.")) }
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

    /// 羽化 and 不透明度: 0–100, as 灵敏度's row; one step of Undo a drag.
    private func percent(_ title: String, value: Double, rest: Double, id: String, set: @escaping (Double) -> Void) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                .fixedSize()
                .frame(minWidth: 64, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { set(rest) }
            SliderTrack(value: Binding(get: { value * 100 }, set: { set($0 / 100) }), range: 0...100, rest: rest * 100, step: 1,
                        detentAtRest: true, onEditingChanged: { session.repairSlider($0) })
                .frame(height: 28)
            SliderField(shown: "\(Int((value * 100).rounded()))", width: 62, parse: { SliderField.number(from: $0) },
                        commit: { set($0.clamped(to: 0...100) / 100) })
        }
        .padding(.horizontal, 16).frame(height: 40)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(Int((value * 100).rounded()))")
        .accessibilityAdjustableAction { d in set((value + (d == .increment ? 0.05 : -0.05)).clamped(to: 0...1)) }
        .accessibilityIdentifier("layers.page.repair." + id)
    }

    // MARK: 大小

    private var size: some View {
        // The picked repair's own shape says which size it is.
        let dust = picked.map { $0 is RepairSpot } ?? (tools.tool == .dust)
        let long = Double(max(source.width, source.height, 1))
        let value = picked?.radius ?? (dust ? tools.dustSize : tools.scratchSize)
        let range = dust ? RepairTools.dustSizes : RepairTools.scratchSizes
        func set(_ v: Double) {
            if dust { tools.dustSize = v } else { tools.scratchSize = v }
            session.changePickedRepair { $0.radius = v }
        }
        // Shown in pixels of the photograph: a spot's radius, a line's half width.
        let px = Int((value * long).rounded())
        return HStack(alignment: .center, spacing: 8) {
            Text(L("Size")).font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                .fixedSize()
                .frame(minWidth: 64, alignment: .leading)
            SliderTrack(value: Binding(get: { log(value.clamped(to: range)) }, set: { set(exp($0)) }),
                        range: log(range.lowerBound)...log(range.upperBound), rest: log(dust ? 0.004 : 0.0015), step: 0.01,
                        detentAtRest: false, onEditingChanged: { session.repairSlider($0) })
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
