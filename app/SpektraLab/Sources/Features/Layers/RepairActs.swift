//  RepairActs.swift — 修复 on the page: what the 图层 panel, the repair page and the canvas ask of the open frame's
//  session. Each act is one step of Undo with a label the history reads (`HistoryFields.repairTable`), refused while an
//  export reads the frame (AGENTS.md trap 34: `exportHolds`), and only on a single photograph: a pair's and a double's
//  piece takes no repair layer, as it takes no mask layer, and the panel's foot says so.
//
//  **A repair made by hand** takes its patch from the canonical decode (`RepairFinding.place`), so it lands a moment
//  after the click (the decode is made once a frame, when its repair layer is first picked: `prepareRepairs`). **自动查找**
//  runs off the main actor and lands as one step that replaces that kind's found repairs and keeps the hand ones; a result
//  for a frame or a layer that has gone is dropped.

import Foundation
import Observation

/// What the repair page holds that is not the edit's: the tool, its sizes, each kind's 灵敏度, a find under way, whether
/// the outlines are drawn. One for the window, as `MaskTools` is.
@MainActor @Observable
final class RepairTools {
    static let shared = RepairTools()

    enum Tool: String, CaseIterable, Sendable { case dust, scratches }
    var tool: Tool = .dust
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
        prepareRepairs()
        return layer.id
    }

    /// **The 图层 panel's 新建修复图层** (DESIGN 2.5.0 §1, `layers.repair`): the frame's repair layer picked where it has
    /// one — the column becomes its page, and no second is made — else a new one made (`makeRepairLayer`, one step).
    @discardableResult
    func newRepairLayerPressed() -> UUID? {
        guard layerPiece.isSingle else { maskNote = L("Repair layers are for single photographs for now"); return nil }
        if let layer = edit.repairs.first {
            pick(row: .repair(layer.id))
            return layer.id
        }
        return makeRepairLayer()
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
        // Its patch: chosen clear of the layer's other repairs.
        var probe = layer
        probe.spots += made.spots; probe.lines += made.lines
        let frameID = self.frameID
        tools.placing = true
        Task {
            defer { tools.placing = false }
            let placed = (try? await RepairFinding.shared.place(probe, source: source, size: size)) ?? probe
            guard self.frameID == frameID else { return }
            let spot = placed.spots.first { $0.id == id }, line = placed.lines.first { $0.id == id }
            self.changeRepairLayer(layerID) { l in
                if let spot { l.spots.append(spot) }
                if let line { l.lines.append(line) }
            }
            self.repairSelection = id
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
