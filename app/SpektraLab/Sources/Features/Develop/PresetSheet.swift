//  PresetSheet.swift — the Edit Combinations sheet (编辑组合; called 预设 / Presets until 2.5.0, DESIGN 2.5.0 §6), opened
//  from the actions menu 冲洗 and 编辑 share. Its store, ids and behaviour are 2.4.2's (`PresetStore`).
//
//  The managed library lives in Settings › LUTs, separate from photo edits.

import SwiftUI

struct PresetSheet: View {
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var renaming: LookPreset?
    @State private var rename = ""
    @State private var missing: String?

    // Kept until callers using the former side selector have migrated.
    enum Side { case combinations, luts }
    let side: Side
    init(session: OpenFrameSession, side: Side = .combinations) {
        self.session = session
        self.side = side
    }

    var body: some View {
        NavigationStack {
            List {
                combinations
                if FeatureFlags.luts {
                    Button(L("Manage LUTs…")) {
                        dismiss()
                        LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
                    }
                }
            }
            .lutManagementList()
            .navigationTitle(L("Edit Combinations")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L("Done")) { dismiss() } } }
            .sheet(isPresented: $saving) { PresetSaveSheet(session: session).appEnvironment(model) }
            .alert(L("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField(L("Name"), text: $rename)
                Button(L("Save")) { if let p = renaming { _ = model.presets.rename(p.id, to: rename) }; renaming = nil }
                Button(L("Cancel"), role: .cancel) { renaming = nil }
            }
        }
        .macPageActions(confirmEnabled: !saving && renaming == nil,
                        cancelEnabled: !saving && renaming == nil,
                        confirm: { dismiss() }, cancel: { dismiss() })
        #if DEBUG
        // MacDriver's `presetApply`: the preset of that name pressed, for a check without a mouse.
        .onReceive(NotificationCenter.default.publisher(for: MacDriver.presetApply)) { n in
            if let name = n.object as? String, let preset = model.presets.presets.first(where: { $0.name == name }) { apply(preset) }
        }
        #endif
    }

    @ViewBuilder private var combinations: some View {
                if let missing { Text(missing).foregroundStyle(.red) }
                if let error = model.presets.error { Text(error).foregroundStyle(.red) }
                Section(L("Combinations")) {
                    if model.presets.presets.isEmpty && model.presets.held.isEmpty {
                        Text(L("No combinations yet")).foregroundStyle(Theme.secondaryText)
                    }
                    ForEach(model.presets.presets) { preset in
                        HStack {
                            Button { apply(preset) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.name)
                                    if FeatureFlags.luts, let ref = preset.lut {
                                        let library = LUTLibrary.shared
                                        if library.isMissing(ref) {
                                            Text(L("Missing: \(ref.name)")).font(.caption).foregroundStyle(Theme.danger)
                                        } else {
                                            Text(L("LUT") + Fmt.dot + (library.asset(ref.id)?.name ?? ref.name))
                                                .font(.caption).foregroundStyle(Theme.secondaryText)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            Menu {
                                Button(L("Rename")) { renaming = preset; rename = preset.name }
                                Button(L("Delete"), role: .destructive) { model.presets.delete(preset.id) }
                            } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                                .accessibilityLabel(preset.name + ", " + L("More"))
                        }
                    }
                    // Kept, listed and not applicable (`HeldPreset`): a newer build's, or one that does not read. Never
                    // rewritten or dropped, so it offers nothing to do.
                    ForEach(model.presets.held) { held in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(held.name ?? L("Unnamed combination")).foregroundStyle(Theme.dim)
                            Text(held.line).font(.caption).foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("presets.held")
                    }
                    if model.presets.canRestore { Button(L("Undo Delete")) { model.presets.restoreDeleted() } }
                }
                Section {
                    Button(L("Save Combination")) { saving = true }
                        .disabled(!model.presets.canWrite)
                }
    }
    private func apply(_ preset: LookPreset) {
        let resolved = preset.batchClip()
        if resolved.loading { missing = L("Loading LUTs…"); return }
        if let name = resolved.missingLUT { missing = L("Missing: \(name)"); return }
        if let line = resolved.clip.missingMaterialsLine { missing = line; return }
        // An export reading this frame: its edit must not move under the file being written (trap 34).
        if session.exportHolds() { missing = L("This picture is being exported. Its edit waits until the export is done."); return }
        // One step of the frame's history, named for the combination (PRD-F §3.3): 编辑组合：name.
        session.recording(.combination, .combination(preset.name)) { model.applyLook(resolved.clip, to: session) }
        dismiss()
    }
}

struct PresetSaveSheet: View {
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picked = ClipboardGroup.defaultSelection

    var body: some View {
        NavigationStack {
            Form {
                TextField(L("Name"), text: $name).submitLabel(.done)
                    .onSubmit { save() }
                SettingsGroupPicker(picked: $picked, edit: session.transferableSettings, offersLensCorrection: false, offersLUT: FeatureFlags.luts && session.transferableSettings.adjustments.lut != nil)
                if let error = model.presets.error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(L("Save Combination")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(L("Save")) { save() }.disabled(!canSave) }
            }
        }
        .macPageActions(confirmTitle: L("Save"), confirmEnabled: canSave, confirm: save, cancel: { dismiss() })
    }
    private var canSave: Bool {
        let available = session.transferableSettings.adjustments.lut == nil ? picked.subtracting([.lut]) : picked
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !available.isEmpty && model.presets.canWrite
    }
    private func save() {
        guard canSave else { return }
        if model.presets.save(name: name, clip: session.clip(groups: picked, sourceName: "")) {
            dismiss()
        }
    }

}

/// Nine V5 rows (HDR the ninth, 2026-11-06); EngineRouter expands to independent
/// canonical leaves. **Decode is a box over its four parts** (2.4.1, `ClipboardGroup.decodeParts`): Exposure,
/// Temperature, Tint and Curve, each a box of its own under it; Decode's own box ticks or unticks all four, and shows
/// a dash while only some are (`Toggle(sources:)`, SwiftUI's mixed state).
struct SettingsGroupPicker: View {
    @Binding var picked: Set<ClipboardGroup>
    let edit: FrameEdit
    /// Lens Correction is a paste's only: a preset never carries a photograph's lens (`SettingsClip.transferable`).
    var offersLensCorrection = true
    /// Combinations only offer the group if a table is chosen.
    var offersLUT = FeatureFlags.luts
    // Decode is Film & Paper's since 2026-10-24 (the exposure, the white balance and the curve); Scene Placement
    // has no control left to set it. HDR is offered only while a screen shows it (`ClipboardGroup.offered`).
    private let afterDecode: [ClipboardGroup] = [.format, .filmEdgeAndDateBack, .hdr]
    private let darkroom: [ClipboardGroup] = [.enlarger, .couplers, .preflash]
    var body: some View {
        row(.filmAndPaper)
        decode
        ForEach(afterDecode.filter { ClipboardGroup.offered.contains($0) }) { row($0) }
        DisclosureGroup(L("Darkroom")) { ForEach(darkroom) { row($0) } }
        ForEach([ClipboardGroup.light, .curve, .colour, .lut, .lens].filter { offersLUT || $0 != .lut }
                    .filter { $0.layer2Tool != nil || ClipboardGroup.offered.contains($0) }) { row($0) }
        if offersLensCorrection { row(.lensCorrection) }
        // PRD-E §9 q10: a copy and a preset carry no mask layer in M1 (`SettingsClip`).
        if FeatureFlags.maskLayers {
            Text(L("Mask layers are not copied.")).font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("copy.masks-note")
        }
    }

    /// Decode's box over its parts, and the parts under it, inset as Edit's rows under a tool's name are.
    @ViewBuilder private var decode: some View {
        Toggle(sources: ClipboardGroup.decodeParts.map(ticked), isOn: \.self) {
            Text(ClipboardGroup.decode.title)
        }
        .tint(Theme.accent).frame(minHeight: 44)
        .accessibilityIdentifier("copy.group.decode")
        ForEach(ClipboardGroup.decodeParts) { part in
            row(part, title: part.partTitle).padding(.leading, 20)
        }
    }

    private func ticked(_ group: ClipboardGroup) -> Binding<Bool> {
        Binding(get: { picked.contains(group) }, set: { on in
            if on { picked.insert(group) } else { picked.remove(group) }
        })
    }

    private func row(_ group: ClipboardGroup, title: String? = nil) -> some View {
        Toggle(isOn: ticked(group)) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title ?? group.title)
                Text(group.summary(of: edit)).font(.caption).foregroundStyle(Theme.secondaryText).lineLimit(2)
            }
        }.tint(Theme.accent).frame(minHeight: 44)
    }
}
