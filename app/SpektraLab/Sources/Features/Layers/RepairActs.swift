//  RepairActs.swift — 修复 on the page: what the 图层 panel, the repair page and the canvas ask of the open frame's
//  session. Each act is one step of Undo with a label the history reads (`HistoryFields.repairTable`), refused while an
//  export reads the frame (AGENTS.md trap 34: `exportHolds`), and only on a single photograph: a pair's and a double's
//  piece takes no repair layer, as it takes no mask layer, and the panel's foot says so.
//
//  **A repair made by hand** takes its patch from the canonical decode (`RepairFinding.place`), so it lands a moment
//  after the click (the decode is made once a frame, when its repair layer is first picked: `prepareRepairs`). **自动查找**
//  runs off the main actor and lands as one step that replaces that kind's found repairs and keeps the hand ones; a result
//  for a frame or a layer that has gone is dropped.
//
//  **The page's controls are the picked repair's where one is picked, and the next one's either way**: 修复 · 仿制, 大小,
//  and a clone's 羽化 and 不透明度 (Lightroom's rule). A repair found automatically that is changed by hand is a hand
//  repair from then on: the next find would otherwise take the change with it.

import Foundation
import Observation

/// What the repair page holds that is not the edit's: the tool, its sizes, each kind's 灵敏度, a find under way, whether
/// the outlines are drawn. One for the window, as `MaskTools` is.
@MainActor @Observable
final class RepairTools {
    static let shared = RepairTools()

    enum Tool: String, CaseIterable, Sendable { case dust, scratches }
    var tool: Tool = .dust
    /// 修复 · 仿制: the kind the next repair by hand is made as.
    var mode: RepairMode = .heal
    /// A clone's soft edge and opacity, 0…1, for the next one.
    var feather = RepairDefaults.feather
    var opacity = RepairDefaults.opacity
    /// 大小, metric (a share of the long edge): the radius a hand spot is given, and half a hand line's width.
    var dustSize = 0.004
    var scratchSize = 0.0015
    static let dustSizes: ClosedRange<Double> = 0.001...0.03
    static let scratchSizes: ClosedRange<Double> = 0.0004...0.01
    /// 灵敏度, 0…100, each kind's; the default 50 (`RepairDetect.thresholds`).
    var dustSensitivity = 50.0
    var scratchSensitivity = 50.0
    /// The kind being found, nil when none is.
    var finding: Tool?
    /// The repairs' outlines on the canvas (the page's switch; off shows the picture alone).
    var outlines = true
    /// A hand repair waiting for its patch.
    var placing = false
    /// What the last find or act said (a cap hit, nothing found, a failure), under the tools until the next.
    var note: String?
}

extension OpenFrameSession {
    /// The repair layers as the page shows them.
    var repairLayers: [RepairLayer] { edit.repairs }
    /// The picked repair layer.
    var pickedRepairLayer: RepairLayer? { repairPick.flatMap { id in edit.repairs.first { $0.id == id } } }
    /// The repair picked on the canvas, where its layer's page is open.
    var pickedRepair: (any RepairMark)? { repairSelection.flatMap { pickedRepairLayer?.mark($0) } }
    /// The picture's cut in S, which no donor may be read past (`RepairPass.Ask.inside`, the develop's own).
    var repairInside: [MaskPoint]? {
        frame.flatMap { RepairPass.inside(picture: edit.pictureGeometry(source: $0.originalSize), source: $0.originalSize) }
    }

    private func repairRefused() -> Bool {
        guard exportHolds() else { return false }
        maskNote = L("This picture is being exported. Its layers wait until the export is done.")
        return true
    }

    /// One repair act: one step named `label` (nil: by the field it moved).
    @discardableResult
    private func repairAct(_ label: HistoryLabel?, _ mutate: (inout [RepairLayer]) -> Void) -> Bool {
        guard layerPiece.isSingle, !repairRefused() else { return false }
        maskNote = nil
        func apply() { change { e in mutate(&e.repairs) } }
        if let label { recording(.develop, label) { apply() } } else { apply() }
        return true
    }

    /// **+ › 新建修复图层**: a new repair layer, picked, named 修复 n, on the decode's geometry as it is now.
    @discardableResult
    func makeRepairLayer() -> UUID? {
        guard layerPiece.isSingle else { maskNote = L("Repair layers are for single photographs for now"); return nil }
        let taken = Set(edit.repairs.map(\.name))
        var n = 1
        while taken.contains(L("Repair \(n)")) { n += 1 }
        let layer = RepairLayer(name: L("Repair \(n)"), madeOn: MaskMadeOn(lensCorrection: edit.decode.lensCorrection, lensWord: lensWord))
        guard repairAct(HistoryLabel("New Repair Layer"), { $0.append(layer) }) else { return nil }
        repairPick = layer.id
        // 修复 owns the canvas now: a mask tool is not in the hand with it (DESIGN 2.5.0 §15).
        MaskTools.shared.putDown()
        prepareRepairs()
        return layer.id
    }

    /// **修复 or 仿制 pressed with an untouched empty layer picked** (DESIGN 2.5.0 §15: the owner's "+ then choose repair
    /// or clone"): that layer becomes a repair layer — it goes and a repair layer is made in one step, New Repair Layer,
    /// which Undo takes back whole. Only a layer with nothing in it (`MaskRules.isUntouched`): any other keeps its kind.
    @discardableResult
    func becomeRepairLayer(_ id: UUID, _ mode: RepairMode) -> UUID? {
        guard layerPiece.isSingle, let layer = edit.layers?[id], MaskRules.isUntouched(layer) else { return nil }
        var made: UUID?
        recording(.develop, HistoryLabel("New Repair Layer")) {
            removeLayer(id)
            if edit.layers?[id] == nil { made = makeRepairLayer() }
        }
        if made != nil { RepairTools.shared.mode = mode }
        return made
    }

    /// **修复 or 仿制 lit with a repair layer picked**: the kind of the next repair. A picked repair of the other kind is
    /// let go and stays what it is: a tool never changes what is made (its own Kind of repair row does, `setRepairMode`).
    func setRepairTool(_ mode: RepairMode) {
        RepairTools.shared.mode = mode
        if let mark = pickedRepair, mark.mode != mode { repairSelection = nil }
    }

    /// A repair picked on the picture (a ring or a line clicked): the tool row follows its kind, so the lit tool, the
    /// page and the next repair agree.
    func selectRepair(_ id: UUID) {
        repairSelection = id
        if let mode = pickedRepair?.mode { RepairTools.shared.mode = mode }
    }

    /// − and 删除图层: the layer goes (Undo restores it); the pick moves to 胶片.
    func removeRepairLayer(_ id: UUID) {
        guard let layer = edit.repairs.first(where: { $0.id == id }) else { return }
        guard repairAct(HistoryLabel("Delete \(layer.name.isEmpty ? L("Repair", as: "the layer kind") : layer.name)"),
                        { $0.removeAll { $0.id == id } }) else { return }
        if repairPick == id { repairPick = nil }
    }

    /// A layer's field changed (the eye, a rename, a repair added or deleted): one step, named by the field.
    func changeRepairLayer(_ id: UUID, _ mutate: (inout RepairLayer) -> Void) {
        guard let i = edit.repairs.firstIndex(where: { $0.id == id }) else { return }
        var layer = edit.repairs[i]
        let was = layer
        mutate(&layer)
        guard layer != was else { return }
        let made = layer
        repairAct(nil) { list in if let j = list.firstIndex(where: { $0.id == id }) { list[j] = made } }
    }

    func setRepairOn(_ id: UUID, _ on: Bool) { changeRepairLayer(id) { $0.on = on } }

    func renameRepairLayer(_ id: UUID, _ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        changeRepairLayer(id) { $0.name = trimmed }
    }

    /// The frame's canonical decode made ahead (a hand repair's patch is then a few milliseconds).
    func prepareRepairs() {
        guard let source = findSource, let size = frame?.originalSize else { return }
        Task.detached(priority: .utility) {
            await RepairFinding.shared.focus(source.tag)
            _ = try? await RepairFinding.shared.canonical(source, size: size)
        }
    }

    /// ⌫, or 删除 on the page: the repair picked on the canvas goes. One step.
    func deleteSelectedRepair() {
        guard let layerID = repairPick, let sel = repairSelection else { return }
        changeRepairLayer(layerID) { l in l.spots.removeAll { $0.id == sel }; l.lines.removeAll { $0.id == sel } }
        repairSelection = nil
    }

    /// The picked repair changed (its kind, size, soft edge, opacity, or where a drag left it): one step, or part of the
    /// slider's.
    func changePickedRepair(_ mutate: (inout any RepairMark) -> Void) {
        guard let layerID = repairPick, let id = repairSelection else { return }
        changeRepairLayer(layerID) { l in
            l.changeMark(id) { m in
                let was = m
                mutate(&m)
                if m.found, !Self.same(m, was) { m.found = false }
            }
        }
    }

    private static func same<M: RepairMark>(_ a: M, _ b: any RepairMark) -> Bool { (b as? M) == a }

    /// 修复 · 仿制 chosen: the picked repair's kind, and the next one's. A repair made a clone keeps its donor, or is given
    /// one beside it.
    func setRepairMode(_ mode: RepairMode) {
        RepairTools.shared.mode = mode
        guard let size = frame?.originalSize, let mark = pickedRepair, mark.mode != mode else { return }
        let inside = repairInside
        changePickedRepair { m in
            m.mode = mode
            guard mode == .clone else { return }
            let r = RepairPass.Repair(m)
            m.shift = m.shift.map { RepairPass.snapped($0, source: size) }
                .flatMap { RepairPass.donorFits(r, shift: $0, source: size, inside: inside) ? $0 : nil }
                ?? RepairPass.besideShift(r, source: size, inside: inside)
        }
    }

    /// The picked repair given a donor beside it, to drag (a heal filled from its edge has none).
    func setRepairSourceBeside() {
        guard let size = frame?.originalSize else { return }
        let inside = repairInside
        changePickedRepair { $0.shift = RepairPass.besideShift(.init($0), source: size, inside: inside) ?? $0.shift }
    }

    /// The picked repair's donor chosen again, as when it was made.
    func chooseRepairSource() {
        guard let layerID = repairPick, let layer = pickedRepairLayer, let id = repairSelection, !repairRefused(),
              let source = findSource, let size = frame?.originalSize else { return }
        let tools = RepairTools.shared, frameID = self.frameID, inside = repairInside, was = layer.mark(id)?.shift
        tools.placing = true
        Task {
            defer { tools.placing = false }
            guard let placed = try? await RepairFinding.shared.place(id, in: layer, source: source, size: size, inside: inside),
                  self.frameID == frameID, self.repairPick == layerID, self.repairSelection == id,
                  self.pickedRepair?.shift == was else { return }
            self.changePickedRepair { $0.shift = placed.shift }
        }
    }

    /// One half of the picked repair's pair moved by whole pixels of the photograph (VoiceOver's actions): what a drag by
    /// as much would do, one step.
    func nudgeRepair(_ grip: RepairGrip, _ dx: Int, _ dy: Int) {
        guard let size = frame?.originalSize, let base = pickedRepair else { return }
        let from = MaskPoint(0.5, 0.5)
        let to = MaskPoint(0.5 + Double(dx) / Double(max(size.width, 1)), 0.5 + Double(dy) / Double(max(size.height, 1)))
        let (mark, allowed) = RepairMove(base: base, grip: grip, from: from, now: to).result(source: size, inside: repairInside)
        guard allowed else { return }
        changePickedRepair { if grip == .donor { $0.shift = mark.shift } else { $0.place(as: mark) } }
    }

    /// A slider of the page took hold of the picked repair, or let it go: one step of Undo over the drag.
    func repairSlider(_ began: Bool) {
        if began { beginHistoryTransaction() } else { endHistoryTransaction() }
    }

    /// A spot by hand at `centre` (S), its radius the tool's size; or a line along `points`. Its patch is chosen on the
    /// canonical decode, then it lands as one step.
    func addRepair(spot centre: MaskPoint? = nil, line points: [MaskPoint]? = nil) {
        guard let layerID = repairPick, let layer = pickedRepairLayer, layer.canAdd, !repairRefused() else { return }
        guard let source = findSource, let size = frame?.originalSize else {
            RepairTools.shared.note = L("The photograph’s original is not here to find in.")
            return
        }
        let tools = RepairTools.shared
        var made = RepairLayer(id: layer.id)
        let id = UUID()
        if let centre { made.spots = [RepairSpot(id: id, centre: centre, radius: tools.dustSize)] }
        else if let points, points.count >= 2 { made.lines = [RepairLine(id: id, points: points, radius: tools.scratchSize)] }
        else { return }
        made.changeMark(id) { $0.mode = tools.mode; $0.feather = tools.feather; $0.opacity = tools.opacity }
        let inside = repairInside
        // Its patch: chosen clear of the layer's other repairs.
        var probe = layer
        probe.spots += made.spots; probe.lines += made.lines
        let frameID = self.frameID
        tools.placing = true
        Task {
            defer { tools.placing = false }
            guard var placed = (try? await RepairFinding.shared.place(id, in: probe, source: source, size: size, inside: inside)) ?? probe.mark(id),
                  self.frameID == frameID else { return }
            // A clone with nowhere to copy from (its donor would leave the picture whichever way) is not made.
            if placed.mode == .clone, placed.shift == nil {
                guard let beside = RepairPass.besideShift(.init(placed), source: size, inside: inside) else {
                    tools.note = L("There is no room in the picture for this clone’s source.")
                    return
                }
                placed.shift = beside
            }
            self.changeRepairLayer(layerID) { l in
                placed.made = l.nextMade
                if let spot = placed as? RepairSpot { l.spots.append(spot) }
                if let line = placed as? RepairLine { l.lines.append(line) }
            }
            if self.repairPick == layerID { self.repairSelection = id }
        }
    }

    /// **自动查找**: the picked layer's dust (or scratches) found on the canonical decode, at the tool's 灵敏度; the
    /// found ones of that kind replaced, the hand ones kept. One step. Said under the tools while it runs, and after.
    func findRepairs(_ kind: RepairTools.Tool) {
        let tools = RepairTools.shared
        guard tools.finding == nil, let layerID = repairPick, let layer = pickedRepairLayer, !repairRefused() else { return }
        guard let source = findSource, let size = frame?.originalSize else {
            tools.note = L("The photograph’s original is not here to find in.")
            return
        }
        let sensitivity = kind == .dust ? tools.dustSensitivity : tools.scratchSensitivity
        tools.finding = kind
        tools.note = nil
        let frameID = self.frameID
        Task {
            defer { if tools.finding == kind { tools.finding = nil } }
            do {
                let found = try await RepairFinding.shared.find(kind == .dust, in: layer, sensitivity: sensitivity, source: source, size: size)
                guard self.frameID == frameID, self.edit.repairs.contains(where: { $0.id == layerID }) else { return }
                self.changeRepairLayer(layerID) { l in
                    // The hand repairs as they are now (made while it looked); the found ones of this kind from the find.
                    if kind == .dust {
                        l.spots = l.spots.filter { !$0.found } + found.spots.filter(\.found)
                        l.dust = found.dust
                    } else {
                        l.lines = l.lines.filter { !$0.found } + found.lines.filter(\.found)
                        l.scratches = found.scratches
                    }
                }
                let n = kind == .dust ? found.spots.filter(\.found).count : found.lines.filter(\.found).count
                let capped = (kind == .dust ? found.dust?.capped : found.scratches?.capped) == true
                if n == 0 { tools.note = kind == .dust ? L("No dust was found. Click a spot to add it by hand.")
                                                       : L("No scratches were found. Drag along one to add it by hand.") }
                else if capped { tools.note = L("Only the \(n) clearest were kept. Lower the sensitivity, or add the rest by hand.") }
            } catch {
                tools.note = L("Finding did not work on this photograph.")
            }
        }
    }
}
