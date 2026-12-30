// Library multi-selection only. A review is read-only. Adopt missing frames
// after confirmation, then check all targets again before the first edit.
import SwiftUI

extension LibraryLocks where Picture == MacImage.ID {
    @MainActor init(_ model: AppServices) {
        let run = MacExportRun.shared
        self.init(activeFrames: model.exporter.activeFrameIDs,
                  queuedFrames: run.isRunning ? run.lines.compactMap(\.frameID) : [],
                  queuedPictures: run.isRunning ? run.pictureIDs : [])
    }
}

enum BatchEditError: LocalizedError {
    case changed
    var errorDescription: String? { L("A picture, export or combination changed. Review the selection again.") }
}

struct BatchEditSelection: Identifiable {
    let id = UUID()
    let rows: [MacImage]
    let revision: Int
}

@MainActor
struct LibraryBatch {
    enum Operation: Equatable {
        case combination(LookPreset, Set<ClipboardGroup>)
        case exposure(RelativeExposure)
    }
    struct Plan: Equatable {
        var eligible: [MacImage.ID] = []
        var skipped: [String] = []
        var problem: String?
        var clipped = 0
        var missingLUT: String?
        var clip: SettingsClip?
        var ready: Bool { !eligible.isEmpty && problem == nil }
    }
    private struct Change {
        let frame: UUID
        let image: MacImage.ID
        let before: FrameEdit
        let after: FrameEdit
    }
    let selection: BatchEditSelection
    let operation: Operation

    func review(_ model: AppServices) -> Plan {
        let store = model.macLibrary
        var plan = Plan()
        guard store.sourceRevision == selection.revision, selection.rows.count > 1,
              !MacBatchDevelop.shared.isRunning else {
            plan.problem = BatchEditError.changed.localizedDescription
            return plan
        }
        switch operation {
        case .combination(let preset, let selected):
            guard model.presets.presets.contains(preset) else {
                plan.problem = BatchEditError.changed.localizedDescription
                return plan
            }
            let resolved = preset.batchClip(selected: selected)
            plan.missingLUT = resolved.missingLUT
            plan.clip = resolved.clip
            if resolved.loading { plan.problem = L("Loading LUTs…") }
            else if resolved.clip.groups.isEmpty { plan.problem = L("Select an available group.") }
            else { plan.problem = resolved.clip.missingMaterialsLine }
        case .exposure(let ev):
            if ev.tenths == 0 { plan.problem = L("Choose a nonzero adjustment.") }
        }
        let held = LibraryLocks(model)
        let current = Dictionary(store.images.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UUID>()
        for original in selection.rows {
            let id = original.id
            let name = original.variantCount > 1 ? "\(original.fileName) · \(original.variantNumber)" : original.fileName
            guard id.source == store.selectedSourceID, let row = current[id],
                  row.variant == original.variant, !row.isTrashed, !row.isRemoved, !row.isOffline else {
                plan.skipped.append(name + " — " + L("Unavailable"))
                continue
            }
            let frame = row.develop.flatMap { model.library.frame($0.frameID) }
            if frame?.isDouble == true {
                plan.skipped.append(name + " — " + L("Double Exposure"))
            } else if row.kind == .pair || frame?.isPair == true {
                plan.skipped.append(name + " — " + L("Half-Frame Pair"))
            } else if held.contains(picture: id, frame: frame?.id) {
                plan.skipped.append(name + " — " + L("Exporting"))
            } else if (row.kind != .raw && row.kind != .raster) || frame.map({ !seen.insert($0.id).inserted }) == true {
                plan.skipped.append(name + " — " + L("Unavailable"))
            } else {
                plan.eligible.append(id)
                if case .exposure(let ev) = operation {
                    let e = frame.map { model.openSession($0.id)?.edit ?? $0.edit }
                    if ev.applied(to: e?.adjustments.exposure ?? 0).clipped { plan.clipped += 1 }
                }
            }
        }
        return plan
    }

    func apply(_ approved: Plan, model: AppServices) async throws {
        let store = model.macLibrary
        try await store.adjustmentHistory.perform {
            guard approved.ready, approved == review(model) else { throw BatchEditError.changed }
            var frames: [MacImage.ID: UUID] = [:]
            let ids = approved.eligible
            // Probing the missing frames yields to other editing surfaces.
            // Do not overwrite a change made while this command was waiting.
            let existing = Set(ids)
            var beforeProbe: [MacImage.ID: (UUID, FrameEdit)] = [:]
            for row in store.images where existing.contains(row.id) {
                guard let id = row.develop?.frameID, let frame = model.library.frame(id) else { continue }
                beforeProbe[row.id] = (id, model.openSession(id)?.edit ?? frame.edit)
            }
            for start in stride(from: 0, to: ids.count, by: CatalogSourcesStore.carryLimit) {
                guard store.sourceRevision == selection.revision else { throw BatchEditError.changed }
                let batch = ids[start..<min(start + CatalogSourcesStore.carryLimit, ids.count)]
                let made = try await store.frames(for: Array(batch), focus: nil)
                frames.merge(made.frames) { a, _ in a }
            }
            guard approved == review(model), Set(frames.values).count == ids.count else { throw BatchEditError.changed }
            let held = LibraryLocks(model)
            let initial = try ids.map { image -> (MacImage.ID, UUID, FrameEdit) in
                guard let id = frames[image], let f = model.library.frame(id), !f.isComposite, !held.contains(picture: image, frame: id) else {
                    throw BatchEditError.changed
                }
                let current = model.openSession(id)?.edit ?? f.edit
                if let prior = beforeProbe[image], prior.0 != id || prior.1 != current { throw BatchEditError.changed }
                return (image, id, current)
            }
            // No suspension across validation, mutation and capture of the real
            // landed values (the paste can generate fresh repair identifiers).
            let actions = MacLibraryActions.shared
            var previews: [UUID] = []
            switch operation {
            case .combination:
                guard let clip = approved.clip else { throw BatchEditError.changed }
                actions.pasteCombination(clip, frames: initial.map { $0.1 }, model: model)
            case .exposure(let ev):
                guard initial.filter({ ev.applied(to: $0.2.adjustments.exposure).clipped }).count == approved.clipped
                else { throw BatchEditError.changed }
                for (_, id, edit) in initial {
                    let result = ev.applied(to: edit.adjustments.exposure).value
                    guard result != edit.adjustments.exposure else { continue }
                    model.change(id, as: .develop, HistoryLabel("Relative Exposure")) { $0.adjustments.exposure = result }
                    if model.openSession(id) == nil && model.library.frame(id)?.shownDevelop == nil { previews.append(id) }
                }
            }
            let changes = initial.compactMap { image, id, edit -> Change? in
                guard let after = model.openSession(id)?.edit ?? model.library.frame(id)?.edit, edit != after else { return nil }
                return Change(frame: id, image: image, before: edit, after: after)
            }
            store.refreshDevelopInfo()
            actions.completedBatch(changes.count, previews: previews, model: model)
            guard !changes.isEmpty else { return nil }
            let groups = approved.clip?.groups
            let revision = selection.revision
            return MacLibraryHistory.Step { [weak model] reverse in
                guard let model, model.macLibrary.sourceRevision == revision else { throw BatchEditError.changed }
                try Self.restore(changes, groups: groups, reverse: reverse, model: model)
            }
        }
    }

    // Reject a conflict on *any* target before restoring *any* target. Keep
    // other Layer 2 edits and asynchronous RAW metadata learned since paste.
    private static func restore(_ changes: [Change], groups: Set<ClipboardGroup>?, reverse: Bool, model: AppServices) throws {
        let held = LibraryLocks(model)
        var edits: [(UUID, FrameEdit)] = []
        for item in changes {
            guard !held.contains(picture: item.image, frame: item.frame),
                  let frame = model.library.frame(item.frame), !frame.isComposite else { throw BatchEditError.changed }
            let current = model.openSession(item.frame)?.edit ?? frame.edit
            var expected = reverse ? item.after : item.before
            var restored = reverse ? item.before : item.after
            if let groups {
                expected.decode.keepCamera(of: current.decode)
                restored.decode.keepCamera(of: current.decode)
                expected.rawExposureFacts = current.rawExposureFacts
                restored.rawExposureFacts = current.rawExposureFacts
                expected.solvedEV = current.solvedEV
                if restored.params.autoExposure == current.params.autoExposure,
                   restored.params.autoExposureMethod == current.params.autoExposureMethod {
                    restored.solvedEV = current.solvedEV
                }
                let want = expected.adjustments, result = restored.adjustments
                expected.adjustments = current.adjustments
                restored.adjustments = current.adjustments
                for tool in groups.compactMap(\.layer2Tool) {
                    expected.adjustments.take(tool, from: want)
                    restored.adjustments.take(tool, from: result)
                }
                guard expected == current else { throw BatchEditError.changed }
            } else {
                guard expected.adjustments.exposure == current.adjustments.exposure else { throw BatchEditError.changed }
                let value = restored.adjustments.exposure
                restored = current
                restored.adjustments.exposure = value
            }
            edits.append((item.frame, restored))
        }
        for (id, edit) in edits {
            model.change(id, as: .develop, reverse ? HistoryLabel("Undo Batch Edit") : HistoryLabel("Redo Batch Edit")) {
                $0 = edit
            }
        }
        model.macLibrary.refreshDevelopInfo()
    }
}

struct BatchEditSheet: View {
    let selection: BatchEditSelection
    let model: AppServices
    @Environment(\.dismiss) private var dismiss
    @State private var relative = false
    @State private var presetID: UUID?
    @State private var groups = Set<ClipboardGroup>()
    @State private var tenths = 0
    @State private var applying = false
    @State private var error: String?

    private var preset: LookPreset? { model.presets.presets.first { $0.id == presetID } }
    private var batch: LibraryBatch? {
        let op: LibraryBatch.Operation
        if relative { op = .exposure(RelativeExposure(tenths: tenths)) }
        else if let preset { op = .combination(preset, groups) }
        else { return nil }
        return LibraryBatch(selection: selection, operation: op)
    }
    private func choose(_ preset: LookPreset?) {
        presetID = preset?.id
        groups = preset?.applicableClip.groups.intersection(ClipboardGroup.offered) ?? []
    }

    var body: some View {
        let action = batch
        let plan = action?.review(model)
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Batch Edit")).font(.headline)
            Picker(L("Batch Edit"), selection: $relative) {
                Text(L("Edit Combinations")).tag(false)
                Text(L("Relative Exposure")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if relative {
                        Stepper(value: $tenths, in: -60...60) {
                            Text(Fmt.signed(Double(tenths) / 10, decimals: 1) + " EV").monospacedDigit()
                        }
                        Text(L("Each step adds or subtracts 0.1 EV from the edited picture. Values keep their precision within ±3 EV. Film Exposure stays unchanged."))
                        if let plan { Text(L("\(plan.clipped) pictures will be limited to ±3 EV.")) }
                    } else { combination }
                    if let plan {
                        Divider()
                        Text(L("\(plan.eligible.count) of \(selection.rows.count) pictures eligible")).font(.headline)
                        if let missing = plan.missingLUT { Text(L("Missing LUT skipped: \(missing)")) }
                        if let problem = plan.problem { Text(problem) }
                        if !plan.skipped.isEmpty {
                            Text(L("Skipped pictures")).font(.headline)
                            LazyVStack(alignment: .leading) {
                                ForEach(plan.skipped.indices, id: \.self) { index in Text(plan.skipped[index]) }
                            }
                        }
                    }
                    if let error { Text(error) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if applying { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Apply")) {
                    guard let action, let plan, !applying else { return }
                    applying = true
                    error = nil
                    Task {
                        defer { applying = false }
                        do {
                            try await action.apply(plan, model: model)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(plan?.ready != true || model.macLibrary.adjustmentHistory.busy)
            }
        }
        .padding(24).frame(width: 520, height: 480)
        .disabled(applying).interactiveDismissDisabled(applying)
        .onAppear { choose(model.presets.presets.first) }
    }

    @ViewBuilder private var combination: some View {
        if model.presets.presets.isEmpty {
            Text(L("Save an edit combination in Develop first."))
        } else {
            Picker(L("Edit Combinations"), selection: Binding(get: { presetID }, set: { id in
                choose(model.presets.presets.first { $0.id == id })
            })) {
                ForEach(model.presets.presets) { item in Text(item.name).tag(Optional(item.id)) }
            }.pickerStyle(.menu)
            if let preset {
                Text(L("Replace only the checked groups.")).font(.subheadline)
                let present = preset.applicableClip.groups
                ForEach(ClipboardGroup.offered.filter { present.contains($0) }) { group in
                    Toggle(group.title, isOn: Binding(
                        get: { groups.contains(group) },
                        set: { if $0 { groups.insert(group) } else { groups.remove(group) } }
                    ))
                }
            }
        }
    }
}
