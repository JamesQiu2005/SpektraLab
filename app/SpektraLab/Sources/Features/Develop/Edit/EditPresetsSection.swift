//  EditPresetsSection.swift — 预设 Presets, the first section of Edit's column on the Mac (DESIGN 2.5.0 §6).
//
//      ▾ ▧ Presets                                                    +
//         ★ Portra warm                                  ● ● ○       ···
//         ☆ Night blue                                   ○ ● ●       ···
//
//  In the tools' own folding form, above them; not a tool (no grip, never moves). Folded or open is kept with the
//  column's layout (`AdjustLayout.presetsOpen`). A row: the star (收藏), the name, one mark per group (Light · Curve ·
//  Colour, filled where the preset holds it; its help and VoiceOver say it in words), and `ellipsis` on hover or focus:
//  Rename · Update with Current Settings · Delete (Undo Delete offered until the column is left). **A click applies
//  it** (Return, the focused row): its groups replaced and nothing else, one step of Undo named *Preset: name*. The +
//  opens Save Preset, a popover: a name, a tick box per group with what it holds now, and the line that masks, repairs
//  and crop are not saved. A preset made by a newer SpektraLab is listed dimmed and offers nothing.
//
//  The store is `EditPresetStore` (`AppServices.editPresets`); the act is `AppServices.applyEditPreset`, refused while
//  an export reads the frame (trap 34) or when the page has moved to another frame since the click.

import SwiftUI

extension AppServices {
    /// One of Edit's presets applied to the frame `session` has open: its groups of Layer 2 replaced, the others, the
    /// masks, the repairs, the crop and everything on the negative as they are; one step of Undo (*Preset: name*). The
    /// preset is looked up now, by id (a rename, a delete or a second window meanwhile is seen). `shown`: the frame
    /// the click was made on — a page that has moved to another frame since is not changed. Returns why it was refused,
    /// or nil.
    @discardableResult
    func applyEditPreset(_ id: UUID, to session: OpenFrameSession, shown: LibraryFrame.ID) -> String? {
        #if DEBUG
        let broken = EditPresetsShown.broken     // `tools/edit_presets_check.sh --self-test`: one rule left out
        #else
        let broken: String? = nil
        #endif
        guard broken == "frame" || (session.frameID == shown && openSession(shown) === session && session.frame != nil) else {
            return L("The photo changed before the preset was applied. Nothing was changed.")
        }
        // An export reading this frame: its edit must not move under the file being written (trap 34).
        guard broken == "export" || !session.exportHolds() else {
            return L("This picture is being exported. Its edit waits until the export is done.")
        }
        guard let preset = editPresets.preset(id) else { return L("This preset is no longer there.") }
        session.recording(.editPreset, .preset(preset.name)) {
            session.changeEdit { $0 = broken == "groups" ? preset.adjustments : preset.applied(to: $0) }
        }
        Task { await editPresets.markUsed(id) }
        return nil
    }
}

extension OpenFrameSession {
    /// Whether a group of Layer 2 holds nothing to put back (its reset would change nothing): the popover's box for it
    /// starts unticked.
    func editGroupAtRest(_ g: EditPresetGroup) -> Bool {
        var b = adjustments
        b.reset(g.tool)
        return b == adjustments
    }
}

struct EditPresetsSection: View {
    let session: OpenFrameSession
    let layout: AdjustLayout
    @Environment(AppServices.self) private var model
    @State private var saving = false
    @State private var renaming: EditPreset?
    @State private var rename = ""
    /// Why the last apply was refused, under the list until the next act.
    @State private var note: String?

    private var store: EditPresetStore { model.editPresets }

    /// The rows in their order, as this body draws them.
    private var rows: [EditPreset] {
        #if DEBUG
        return EditPresetsShown.listed(store)
        #else
        return store.listed
        #endif
    }

    var body: some View {
        #if DEBUG
        // What this body draws, recorded as it is made (`MacEditPresetsCheck` reads it). Not through `onChange`: SwiftUI
        // runs an `onChange` action in a pass after the view update, and in an app that is never active (the screen at
        // the login window) that pass can wait seconds past the update that drew the rows — F7 read a star the rows
        // already had (2 of 4 runs, 2026-11-25: the body had made the starred row, the action had not run).
        let _ = EditPresetsShown.record(EditPresetsShown(rows: rows, store: store, open: layout.presetsOpen, frame: session.frameID))
        #endif
        VStack(spacing: 0) {
            Rectangle().fill(Theme.rule).frame(height: 0.5)
            FoldHeader(open: layout.presetsOpen, symbol: "square.stack.3d.up",
                       toggle: { withAnimation(.easeOut(duration: 0.18)) { layout.togglePresets() } }) {
                FoldTitle(L("Presets"), open: layout.presetsOpen)
            } accessory: {
                Button { note = nil; saving = true } label: {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 22, height: 22)
                        .background(Theme.card, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressStyle())
                .disabled(!store.canWrite || !store.loaded)
                .help(L("Save Preset"))
                .accessibilityLabel(L("Save Preset"))
                .accessibilityIdentifier("edit.presets.save")
                .popover(isPresented: $saving, arrowEdge: .trailing) {
                    EditPresetSavePopover(session: session, store: store) { saving = false }
                }
            }
            .help(layout.presetsOpen ? L("Put \(L("Presets")) away") : L("Open \(L("Presets"))"))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("edit.presets.header")
            if layout.presetsOpen { list.padding(.bottom, 8) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("edit.presets")
        // Undo Delete stays offered until the column is left, as the combinations' does.
        .onDisappear { store.forgetDeleted() }
        .alert(L("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("Name"), text: $rename)
            Button(L("Save")) {
                if let p = renaming { let name = rename; Task { await store.rename(p.id, to: name) } }
                renaming = nil
            }
            Button(L("Cancel"), role: .cancel) { renaming = nil }
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: EditPresetsShown.press)) { n in
            // The driver's click on a row, through the row's own action (`MacEditPresetsCheck`).
            if let id = n.object as? UUID { apply(id, shown: n.userInfo?["shown"] as? UUID ?? session.frameID) }
        }
        .onReceive(NotificationCenter.default.publisher(for: EditPresetsShown.openSave)) { n in
            // The driver's + (and its popover put away again, with `false`), for a capture of what it draws.
            saving = (n.object as? Bool) ?? true
        }
        #endif
    }

    @ViewBuilder private var list: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 0) {
            if store.loaded && rows.isEmpty && store.held.isEmpty {
                Text(L("No presets yet. Set Light, Curve or Colour, then press +."))
                    .font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .accessibilityIdentifier("edit.presets.empty")
            }
            ForEach(rows) { p in
                EditPresetRow(preset: p,
                              apply: { apply(p.id, shown: session.frameID) },
                              star: { Task { await store.toggleFavourite(p.id) } },
                              rename: { renaming = p; rename = p.name },
                              update: { let a = session.adjustments; Task { await store.update(p.id, from: a) } },
                              delete: { Task { await store.delete(p.id) } })
            }
            ForEach(store.held) { h in
                VStack(alignment: .leading, spacing: 2) {
                    Text(h.name ?? L("Unnamed preset")).font(Theme.Font.ui(12.5)).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(h.line).font(Theme.Font.note).foregroundStyle(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .padding(.vertical, 2)
                // The name under the rows' names: past the star's 22 pt and the row's 8 pt gap.
                .padding(.leading, 16 + 22 + 8).padding(.trailing, 16)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("edit.presets.held")
            }
            if let deleted = store.deleted {
                HStack(spacing: 6) {
                    Text(L("Deleted “\(deleted.name)”")).font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    TextButton(title: L("Undo Delete"), color: Theme.accent, font: Theme.Font.ui(12, .semibold)) {
                        Task { await store.restoreDeleted() }
                    }
                    .accessibilityIdentifier("edit.presets.undo-delete")
                }
                .padding(.horizontal, 16)
            }
            if let line = note ?? store.error {
                Text(line).font(Theme.Font.note).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 4)
                    .accessibilityIdentifier("edit.presets.note")
            }
        }
    }

    private func apply(_ id: UUID, shown: LibraryFrame.ID) {
        note = model.applyEditPreset(id, to: session, shown: shown)
    }
}

/// One preset's row: the star, the name, the groups' marks, and its menu on hover or focus.
struct EditPresetRow: View {
    let preset: EditPreset
    let apply: () -> Void
    let star: () -> Void
    let rename: () -> Void
    let update: () -> Void
    let delete: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    /// The preset names a LUT the app no longer has (DESIGN §6): its mark says so, and applying it applies the other
    /// groups and leaves the LUT's missing state (§7).
    private var missingLUT: Bool { FeatureFlags.luts && preset.groups.contains(.lut) && LUTLibrary.shared.isMissing(preset.adjustments.lut) }
    private var help: String {
        guard missingLUT, let name = preset.adjustments.lut?.name else { return preset.replacesLine }
        return LUTWords.sentences([preset.replacesLine + (Language.shared.current == .english ? "." : "。"), L("Missing: \(name)")])
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: star) {
                Image(systemName: preset.favourite != nil ? "star.fill" : "star")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(preset.favourite != nil ? Theme.text : Theme.dim)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .help(L("Favourite"))
            .accessibilityLabel(L("Favourite"))
            .accessibilityValue(preset.favourite != nil ? L("On") : L("Off"))
            .accessibilityIdentifier("edit.presets.star")
            Button(action: apply) {
                HStack(spacing: 8) {
                    // Whole, wrapped onto a second line where it must: never cut to "…" (PAGES.md rule 4; a name is up to 80 characters).
                    Text(preset.name).font(Theme.Font.ui(12.5)).foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 6)
                    EditPresetMarks(groups: preset.groups, missingLUT: missingLUT)
                }
                .frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(preset.name)
            .accessibilityValue(help)
            .accessibilityHint(L("Applies the preset"))
            .accessibilityIdentifier("edit.presets.row")
            Menu {
                Button(L("Rename"), action: rename)
                Button(L("Update with Current Settings"), action: update)
                Divider()
                Button(L("Delete"), role: .destructive, action: delete)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text)
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .opacity(hovering || focused ? 1 : 0)
            .accessibilityLabel(preset.name + ", " + L("More"))
            .accessibilityIdentifier("edit.presets.more")
        }
        .padding(.leading, 16).padding(.trailing, 16)
        .padding(.vertical, 3)
        .frame(minHeight: 28)
        .background(hovering || focused ? Theme.card.opacity(0.5) : Color.clear)
        .onHover { hovering = $0 }
        .focusable()
        .focused($focused)
        .onKeyPress(.return) { apply(); return .handled }
        .accessibilityElement(children: .contain)
    }
}

/// The groups' small marks, Light · Curve · Colour · LUT: filled where the preset holds the group; the LUT's a warning
/// triangle in `Theme.danger` where the LUT it names is missing.
struct EditPresetMarks: View {
    let groups: Set<EditPresetGroup>
    var missingLUT = false
    var body: some View {
        HStack(spacing: 4) {
            ForEach(EditPresetGroup.marks) { g in
                Group {
                    if g == .lut, missingLUT {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Theme.danger).frame(width: 9, height: 9)
                    } else if groups.contains(g) { Circle().fill(Theme.secondaryText).frame(width: 6, height: 6) }
                    else { Circle().strokeBorder(Theme.dim, lineWidth: 1).frame(width: 6, height: 6) }
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Save Preset, from the section's +: a name, one tick box per group with what it holds now, and what is never saved.
struct EditPresetSavePopover: View {
    let session: OpenFrameSession
    let store: EditPresetStore
    let close: () -> Void
    @State private var name = ""
    @State private var picked: Set<EditPresetGroup> = []
    @State private var started = false
    /// A save under way: a second press waits for it rather than adding the preset twice.
    @State private var writing = false
    @FocusState private var typing: Bool

    var body: some View {
        let check = store.check(name: name)
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Save Preset")).font(Theme.Font.ui(14, .semibold)).foregroundStyle(Theme.text)
            VStack(alignment: .leading, spacing: 6) {
                TextField("", text: $name, prompt: Text(L("Name")).foregroundColor(Theme.dim))
                    .textFieldStyle(.plain)
                    .font(Theme.Font.ui(13)).foregroundStyle(Theme.text)
                    .focused($typing)
                    // The field's own edge says the focus: the system's ring is a thick capsule over a square field.
                    .focusEffectDisabled()
                    // Return is the popover's own confirm (`macPageActions`, through the field too): no `onSubmit` beside it,
                    // which made one Return two saves.
                    .accessibilityLabel(L("Name"))
                    .accessibilityIdentifier("edit.presets.name")
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(typing ? Theme.secondaryText : Color.clear, lineWidth: 1))
                if case .replaces = check { taken(Theme.secondaryText) } else if check == .heldName { taken(Theme.danger) }
            }
            VStack(spacing: 0) {
                ForEach(EditPresetGroup.marks) { g in
                    if g != EditPresetGroup.marks.first { Rectangle().fill(Theme.rule).frame(height: 0.5).padding(.leading, 38) }
                    row(g)
                }
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous))
            Text(L("Masks, repairs and crop are not saved."))
                .font(Theme.Font.note).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                button(L("Cancel"), primary: false, action: close)
                button(replaces ? L("Replace") : L("Save"), primary: true, action: save)
                    .rowEnabled(canSave)
                    .accessibilityIdentifier("edit.presets.confirm")
            }
        }
        .padding(16)
        .frame(width: 300)
        .presentationBackground(Theme.sheet)
        .presentationCompactAdaptation(.popover)
        .task { typing = true }
        .onAppear {
            guard !started else { return }
            started = true
            picked = Set(EditPresetGroup.marks.filter { !session.editGroupAtRest($0) })
        }
        .macPageActions(confirmTitle: replaces ? L("Replace") : L("Save"), confirmEnabled: canSave, confirm: save, cancel: close)
    }

    /// One group: ticked or not, its name, and what of it would be saved at the row's end.
    private func row(_ g: EditPresetGroup) -> some View {
        let on = picked.contains(g)
        return Button { if on { picked.remove(g) } else { picked.insert(g) } } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                TickBox(on: on, side: 16).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                Text(g.title).font(Theme.Font.ui(13)).foregroundStyle(Theme.text)
                Spacer(minLength: 12)
                Text(Self.unbroken(session.adjustments.summary(g.tool))).font(Theme.Font.note).foregroundStyle(on ? Theme.secondaryText : Theme.dim)
                    // Whole, wrapped: never cut to "…" (PAGES.md).
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(g.title)
        .accessibilityValue(on ? L("On") : L("Off"))
        .accessibilityIdentifier("edit.presets.group.\(g.rawValue)")
    }

    /// A summary that wraps between its settings, never between one and its value.
    static func unbroken(_ summary: String) -> String {
        summary.components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "\u{00A0}").replacingOccurrences(of: "−", with: "\u{2060}−\u{2060}") }
            .joined(separator: "\u{00A0}· ")
    }

    private func taken(_ colour: Color) -> some View {
        Text(L("A preset with this name already exists")).font(Theme.Font.note).foregroundStyle(colour)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The panels' button: a capsule 28 high (DESIGN §15's grid), the two sharing the row.
    private func button(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(Theme.Font.ui(12.5, .semibold)).foregroundStyle(primary ? Theme.onSelection : Theme.text)
                .frame(maxWidth: .infinity, minHeight: 28)
                .background(primary ? Theme.accent : Theme.card, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle(scale: 0.98))
    }

    private var replaces: Bool { if case .replaces = store.check(name: name) { true } else { false } }
    private var canSave: Bool {
        guard store.canWrite, !picked.isEmpty else { return false }
        switch store.check(name: name) {
        case .empty, .heldName: return false
        case .free, .replaces: return true
        }
    }
    private func save() {
        guard canSave, !writing else { return }
        var replacing: UUID?
        if case .replaces(let id) = store.check(name: name) { replacing = id }
        let (n, g, a) = (name, picked, session.adjustments)
        writing = true
        Task {
            let ok = await store.save(name: n, groups: g, from: a, replacing: replacing)
            writing = false
            if ok { close() }
        }
    }
}

#if DEBUG
/// What the section shows, as the in-app check reads it (`MacEditPresetsCheck`): the rows in order, each with its
/// marks, the held ones, the empty line, and whether it is open.
struct EditPresetsShown: Equatable {
    struct Row: Equatable { var id: UUID; var name: String; var marks: [Bool]; var favourite: Bool; var help: String; var missingLUT = false }
    var rows: [Row]
    var held: [String]
    var empty: Bool
    var open: Bool
    var error: String?
    /// The frame whose page draws it.
    var frame: UUID

    /// `rows`: the rows as the body draws them (`listed`).
    @MainActor init(rows listed: [EditPreset], store: EditPresetStore, open: Bool, frame: UUID) {
        self.frame = frame
        rows = listed.map { p in
            Row(id: p.id, name: p.name, marks: EditPresetGroup.marks.map(p.groups.contains), favourite: p.favourite != nil,
                help: p.replacesLine, missingLUT: FeatureFlags.luts && p.groups.contains(.lut) && LUTLibrary.shared.isMissing(p.adjustments.lut))
        }
        held = store.held.map { ($0.name ?? "") + " · " + $0.line }
        empty = store.loaded && store.presets.isEmpty && store.held.isEmpty
        self.open = open
        error = store.error
    }

    /// The section's body drew this: what the check reads (`last`), and how many times a body has been made.
    @MainActor static func record(_ shown: EditPresetsShown) { made += 1; last = shown }
    @MainActor static var made = 0
    @MainActor static var last: EditPresetsShown?

    /// The rows the section draws: the store's, in its order. `--edit-presets-check-break star` (the check's own
    /// mutant) draws each preset's star as it was when the section first drew it — a view that does not follow the
    /// store — so F7 must go red on it.
    @MainActor static func listed(_ store: EditPresetStore) -> [EditPreset] {
        guard broken == "star" else { return store.listed }
        return EditPreset.ordered(store.presets.map { p in
            var q = p
            if let kept = frozenStars[p.id] { q.favourite = kept } else { frozenStars[p.id] = p.favourite }
            return q
        })
    }
    @MainActor private static var frozenStars: [UUID: Date?] = [:]
    /// `--edit-presets-check-break frame|export|groups|star`: the apply's rule left out, or the star not drawn (its check
    /// must be red on each).
    @MainActor static var broken: String?
    /// A row pressed, through its own action: the object the preset's id, `userInfo["shown"]` the frame it was clicked on.
    static let press = Notification.Name("spk.drive.editPresets.press")
    /// The + pressed (object `false`: the popover put away).
    static let openSave = Notification.Name("spk.drive.editPresets.save")
}
#endif
