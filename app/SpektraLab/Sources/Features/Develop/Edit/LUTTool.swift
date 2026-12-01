//  LUTTool.swift — the LUT: Edit's tool (`AdjustTool.lut`), the manager on the Edit Combinations sheet's LUTs side,
//  and the import they share (DESIGN 2.5.0 §7).
//
//      ▾ ◻ LUT                                              ●  ↺  ⠿
//         (on)  Kodak 2383 D65                                    ▾
//         Intensity   ─────────────●───                        80 %
//
//  - **The tool** (Mac's column): `SpkToggle` (the choice and the intensity kept while off), a pop-up of the managed
//    LUTs — None, the list, Import LUT…, Manage LUTs… — then Intensity, 0 to 100 %, 100 at rest. Off, None or 0 %: the
//    pass does not run. Every change is one step of Undo; Intensity's drag is one step (`beganEdit` … `endedEdit`), as
//    every slider of Edit's is. **Missing** (the asset gone, or its copy): *Missing: name* in `Theme.danger` where the
//    name was, with Import LUT… and Remove; the picture is drawn without it everywhere. **HDR**: the LUT is not
//    applied to an HDR picture (`Layer2LUT`'s header says why), and the tool says so under the slider.
//  - **The manager**: a row a LUT — its name, its size and declared encoding in `Theme.dim`, and `ellipsis`: Rename ·
//    Encoding ▸ (sRGB · Display P3 · Rec. 709) · Remove, which asks first and names the presets that use it. Import
//    LUT… under the list. Each file of an import is read off the main actor and joins the list or is refused, one line
//    each, in a list that stays until dismissed; a batch asks once what its tables expect (`LUTEncodingAsk`).
//
//  The model is `LUTLibrary` (`Services/LUTStore.swift`); the pass is `Layer2LUT`.

import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension OpenFrameSession {
    /// `asset` chosen for this frame's LUT: the switch and the intensity as they were (on at 100 % for a first choice);
    /// nil is None. One step of Undo.
    func chooseLUT(_ asset: LUTAsset?) {
        changeEdit { a in
            guard let asset else { a.lut = nil; return }
            let was = a.lut
            a.lut = LUTReference(id: asset.id, name: asset.name, on: was?.on ?? true, intensity: was?.intensity ?? 100)
        }
    }

    /// An import's first LUT chosen for the frame it was asked on — **only where a page still shows it** (`isHeld`, and the
    /// session the app hands that frame's page is this one) and no export reads it (trap 34). The import runs behind a
    /// sheet and a panel; a person may have gone to another frame meanwhile, whose page is another session. Until
    /// 2026-11-25 the guard compared this session's frame with itself, so the LUT and its step of Undo landed on a frame
    /// no longer on screen. Returns what was done, for the page's note and a check.
    enum ImportedChoice: Equatable { case chosen, alreadyChosen, notShown, exporting }
    func chooseImported(_ asset: LUTAsset, askedOn frame: LibraryFrame.ID, shownBy model: AppServices) -> ImportedChoice {
        var shown = frameID == frame && isHeld && model.openSession(frame) === self
        #if DEBUG
        if Layer2LUT.brokenImportGuard { shown = frameID == frame }
        #endif
        guard shown else { return .notShown }
        if exportHolds() { return .exporting }
        if adjustments.lut?.id == asset.id { return .alreadyChosen }
        chooseLUT(asset)
        return .chosen
    }

    /// The LUT's switch. One step of Undo; nothing without a LUT chosen.
    func switchLUT(_ on: Bool) {
        guard adjustments.lut?.on != on, adjustments.lut != nil else { return }
        changeEdit { $0.lut?.on = on }
    }
}

/// The `.cube` panel (Finder's), several at once. A check's answer stands in for it (`debugAnswer`).
@MainActor
enum LUTImportPanel {
    #if DEBUG
    /// `nil` shows the real panel; `.some(nil)` is Cancel; `.some(urls)` those picked. Taken once.
    static var debugAnswer: [URL]??
    #endif

    static func choose() async -> [URL]? {
        #if DEBUG
        if let answer = debugAnswer { debugAnswer = nil; return answer }
        #endif
        guard let cls = NSClassFromString("NSOpenPanel") as? NSObject.Type,
              let panel = cls.perform(NSSelectorFromString("openPanel"))?.takeUnretainedValue() as? NSObject else { return nil }
        panel.setValue(true, forKey: "canChooseFiles")
        panel.setValue(false, forKey: "canChooseDirectories")
        panel.setValue(true, forKey: "allowsMultipleSelection")
        panel.setValue(L("Import"), forKey: "prompt")
        // The filter is the panel's courtesy: every file is checked by its content (`CubeParser`).
        if let cube = UTType(filenameExtension: "cube") { panel.setValue([cube], forKey: "allowedContentTypes") }
        return await withCheckedContinuation { (continuation: CheckedContinuation<[URL]?, Never>) in
            typealias Handler = @convention(block) (Int) -> Void
            let handler: Handler = { response in
                continuation.resume(returning: response == 1 ? panel.value(forKey: "URLs") as? [URL] : nil)
            }
            let sheet = NSSelectorFromString("beginSheetModalForWindow:completionHandler:")
            if let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.keyWindow,
               let native = MacDisplay.nsWindow(for: window), panel.responds(to: sheet) {
                typealias Begin = @convention(c) (NSObject, Selector, NSObject, @escaping Handler) -> Void
                unsafeBitCast(panel.method(for: sheet), to: Begin.self)(panel, sheet, native, handler)
            } else {
                let begin = NSSelectorFromString("beginWithCompletionHandler:")
                typealias Begin = @convention(c) (NSObject, Selector, @escaping Handler) -> Void
                unsafeBitCast(panel.method(for: begin), to: Begin.self)(panel, begin, handler)
            }
        }
    }
}

/// An import under way: the files picked, waiting for the batch's answer to what they expect.
struct LUTImportAsk: Identifiable, Equatable {
    let id = UUID()
    var files: [URL]
}

/// "These LUTs expect": asked once a batch, sRGB preselected (DESIGN §7).
struct LUTEncodingAsk: View {
    let ask: LUTImportAsk
    let go: (LUTEncoding) -> Void
    let cancel: () -> Void
    @State private var encoding = LUTEncoding.default

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ask.files.count == 1 ? L("This LUT expects") : L("These LUTs expect"))
                .font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text)
            SegmentedSwitch(options: LUTEncoding.allCases, selection: $encoding, title: \.title)
                .accessibilityIdentifier("luts.import.encoding")
            Text(L("A LUT made for video or for most photo editors expects sRGB or Rec. 709."))
                .font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("It can be changed for each LUT afterwards."))
                .font(Theme.Font.note).foregroundStyle(Theme.dim)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                TextButton(title: L("Cancel"), font: Theme.Font.ui(12.5), action: cancel)
                TextButton(title: L("Import"), color: Theme.accent, font: Theme.Font.ui(12.5, .semibold)) { go(encoding) }
                    .accessibilityIdentifier("luts.import.confirm")
            }
        }
        .padding(16)
        .frame(width: 340)
        .background(Theme.sheet)
        .macPageActions(confirmTitle: L("Import"), confirm: { go(encoding) }, cancel: cancel)
    }
}

/// The last import's lines, one a file, until dismissed.
struct LUTOutcomes: View {
    let library: LUTLibrary
    var body: some View {
        if !library.outcomes.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(library.outcomes) { o in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: o.refused ? "xmark.circle" : "checkmark.circle")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(o.refused ? Theme.danger : Theme.secondaryText)
                        Text(o.file + Fmt.dot + o.line)
                            .font(Theme.Font.note).foregroundStyle(o.refused ? Theme.danger : Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("luts.outcome")
                }
                TextButton(title: L("Dismiss"), color: Theme.accent, font: Theme.Font.ui(12, .semibold)) { library.dismissOutcomes() }
                    .accessibilityIdentifier("luts.outcomes.dismiss")
            }
        }
    }
}

/// Edit's LUT tool, in its section of the column.
struct LUTToolControls: View {
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model
    private var library: LUTLibrary { .shared }
    @State private var asking: LUTImportAsk?
    @State private var managing = false
    @State private var note: String?

    var body: some View {
        let a = session.shownAdjustments
        let ref = a.lut
        let state = library.state(of: ref)
        #if DEBUG
        // What this body draws, recorded as it is made (an `onChange` action can run seconds late in a never-active app).
        let _ = LUTToolShown.record(LUTToolShown(session: session, library: library))
        #endif
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SpkToggle(isOn: Binding(get: { ref?.on ?? false }, set: { session.switchLUT($0) }), size: .compact)
                    .rowEnabled(ref != nil)
                    .accessibilityLabel(L("LUT"))
                    .accessibilityIdentifier("edit.lut.on")
                if case .missing(let name) = state {
                    Text(L("Missing: \(name)")).font(Theme.Font.ui(12.5, .medium)).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("edit.lut.missing")
                    Spacer(minLength: 4)
                } else {
                    picker(ref)
                }
            }
            .frame(minHeight: 26)
            if case .missing = state {
                HStack(spacing: 12) {
                    TextButton(title: L("Import LUT…"), color: Theme.accent, font: Theme.Font.ui(12, .semibold)) { startImport() }
                        .accessibilityIdentifier("edit.lut.missing.import")
                    TextButton(title: L("Remove"), color: Theme.accent, font: Theme.Font.ui(12, .semibold)) { session.chooseLUT(nil) }
                        .accessibilityIdentifier("edit.lut.missing.remove")
                }
            }
            EditSlider(title: L("Intensity"), value: Binding(
                get: { ref?.intensity ?? LUTReference.intensityRange.upperBound },
                set: { v in session.moveEdit { if $0.lut != nil { $0.lut?.intensity = min(max(v, 0), 100) } } }),
                range: LUTReference.intensityRange, rest: 100, text: { "\(Int($0.rounded())) %" }, detentAtRest: true,
                editing: { $0 ? session.beganEdit() : session.endedEdit() })
                .rowEnabled(ref != nil)
                .accessibilityIdentifier("edit.lut.intensity")
            if ref != nil, session.edit.holdsLUTForHDR {
                Text(L("Not applied to an HDR picture"))
                    .font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("edit.lut.hdr")
            }
            if let note {
                Text(note).font(Theme.Font.note).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            LUTOutcomes(library: library)
        }
        .onDisappear { session.endedEdit() }
        .sheet(item: $asking) { ask in
            LUTEncodingAsk(ask: ask, go: { e in asking = nil; run(ask, e) }, cancel: { asking = nil })
        }
        .sheet(isPresented: $managing) { PresetSheet(session: session, side: .luts).appEnvironment(model) }
        #if DEBUG
        // The check's Manage LUTs…, through the tool's own sheet (`MacLUTCheck`).
        .onReceive(NotificationCenter.default.publisher(for: LUTToolShown.manage)) { _ in managing = true }
        #endif
    }

    private func picker(_ ref: LUTReference?) -> some View {
        Menu {
            Button { session.chooseLUT(nil) } label: { check(L("None"), ref == nil) }
            if !library.assets.isEmpty { Divider() }
            ForEach(library.assets) { asset in
                Button { session.chooseLUT(asset) } label: { check(asset.name, ref?.id == asset.id) }
                    .disabled(!library.present.contains(asset.id))
            }
            Divider()
            Button(L("Import LUT…")) { startImport() }
            Button(L("Manage LUTs…")) { managing = true }
        } label: {
            HStack(spacing: 4) {
                // The library not read yet (a launch's first moments): the name it was chosen under, never None or Missing.
                // Whole, wrapped where it must: never cut to "…" (PAGES.md rule 4).
                Text(ref.flatMap { library.asset($0.id)?.name ?? (library.loaded ? nil : $0.name) } ?? L("None"))
                    .font(Theme.Font.ui(12.5, .medium)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.dim)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel(L("LUT"))
        .accessibilityValue(ref.flatMap { library.asset($0.id)?.name } ?? L("None"))
        .accessibilityIdentifier("edit.lut.choice")
    }

    @ViewBuilder private func check(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func startImport() {
        note = nil
        Task {
            guard let urls = await LUTImportPanel.choose(), !urls.isEmpty else { return }
            asking = LUTImportAsk(files: urls)
        }
    }

    /// The batch imported; the first LUT it added (or brought back) chosen for this frame where the page still shows
    /// the frame it was asked on and no export reads it (trap 34).
    private func run(_ ask: LUTImportAsk, _ e: LUTEncoding) {
        let frame = session.frameID
        Task {
            let out = await library.importFiles(ask.files, encoding: e)
            let first = out.lazy.compactMap { o -> LUTAsset? in
                switch o.result { case .added(let a), .restored(let a): a; case .refused: nil }
            }.first
            guard let first else { return }
            if session.chooseImported(first, askedOn: frame, shownBy: model) == .exporting {
                note = L("This picture is being exported. Its edit waits until the export is done.")
            }
        }
    }
}

/// The LUTs side of the Edit Combinations sheet.
struct LUTManagerList: View {
    let presets: EditPresetStore
    private var library: LUTLibrary { .shared }
    @State private var asking: LUTImportAsk?
    @State private var renaming: LUTAsset?
    @State private var rename = ""
    @State private var removing: LUTAsset?

    var body: some View {
        Section {
            if library.loaded && library.assets.isEmpty {
                Text(L("No LUTs yet")).foregroundStyle(Theme.secondaryText).accessibilityIdentifier("luts.empty")
            }
            ForEach(library.assets) { a in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.name).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                        if !library.present.contains(a.id) {
                            Text(L("Missing: \(a.name)")).font(.caption).foregroundStyle(Theme.danger)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(a.detail).font(.caption).foregroundStyle(Theme.dim).lineLimit(1).fixedSize()
                    Menu {
                        Button(L("Rename")) { renaming = a; rename = a.name }
                        Menu(L("Encoding")) {
                            ForEach(LUTEncoding.allCases) { e in
                                Button { Task { await library.setEncoding(a.id, e) } } label: {
                                    if e == a.encoding { Label(e.title, systemImage: "checkmark") } else { Text(e.title) }
                                }
                            }
                        }
                        Divider()
                        // Not while an export runs (`LUTLibrary.removeRefusal`): it says why, in the words an export's
                        // other refusals use.
                        Button(L("Remove"), role: .destructive) { removing = a }
                            .disabled(library.removeRefusal?() != nil)
                        if let why = library.removeRefusal?() { Text(why) }
                    } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                        .accessibilityLabel(a.name + ", " + L("More"))
                        .accessibilityIdentifier("luts.more")
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("luts.row")
            }
            if let error = library.error { Text(error).foregroundStyle(Theme.danger) }
        }
        Section {
            Button(L("Import LUT…")) { startImport() }
                .disabled(!library.canWrite || library.importing)
                .accessibilityIdentifier("luts.import")
            if !library.outcomes.isEmpty { LUTOutcomes(library: library) }
        }
        .sheet(item: $asking) { ask in
            LUTEncodingAsk(ask: ask, go: { e in asking = nil; Task { await library.importFiles(ask.files, encoding: e) } },
                           cancel: { asking = nil })
        }
        .alert(L("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L("Name"), text: $rename)
            Button(L("Save")) { if let a = renaming { let n = rename; Task { await library.rename(a.id, to: n) } }; renaming = nil }
            Button(L("Cancel"), role: .cancel) { renaming = nil }
        }
        .confirmationDialog(removing.map { L("Remove “\($0.name)”?") } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button(L("Remove"), role: .destructive) { if let a = removing { Task { await library.remove(a.id) } }; removing = nil }
            Button(L("Cancel"), role: .cancel) { removing = nil }
        } message: {
            Text(removing.map { Self.removeLine(for: $0, presets: presets) } ?? "")
        }
    }

    /// What Remove says first (DESIGN §7): the presets that use it, by name, and what becomes of the pictures.
    @MainActor static func removeLine(for a: LUTAsset, presets: EditPresetStore) -> String {
        let users = presets.presets.filter { $0.groups.contains(.lut) && $0.adjustments.lut?.id == a.id }.map(\.name)
        let pictures = L("Pictures that use it will be drawn without it and will say so.")
        guard !users.isEmpty else { return pictures }
        let used = users.count == 1 ? L("Used by 1 preset: \(users[0]).")
            : L("Used by \(users.count) presets: \(LUTWords.names(users)).")
        return LUTWords.sentences([used, pictures])
    }

    private func startImport() {
        Task {
            guard let urls = await LUTImportPanel.choose(), !urls.isEmpty else { return }
            asking = LUTImportAsk(files: urls)
        }
    }
}

#if DEBUG
/// What the tool shows, for the in-app check (`MacLUTCheck`).
struct LUTToolShown: Equatable {
    var choice: String?
    var on: Bool
    var intensity: Double
    var missing: String?
    var hdrLine: Bool
    @MainActor init(session: OpenFrameSession, library: LUTLibrary) {
        let ref = session.shownAdjustments.lut
        choice = ref.flatMap { library.asset($0.id)?.name }
        on = ref?.on ?? false
        intensity = ref?.intensity ?? 100
        if case .missing(let n) = library.state(of: ref) { missing = n }
        hdrLine = ref != nil && session.edit.holdsLUTForHDR
    }
    @MainActor static var last: LUTToolShown?
    @MainActor static func record(_ s: LUTToolShown) { last = s }
    /// Manage LUTs… pressed (the check's).
    static let manage = Notification.Name("spk.drive.lut.manage")
}
#endif

extension MacExportRun {
    /// The export summary's line for the pictures written without their LUT because it is missing (DESIGN §7: the
    /// picture is drawn without it, and the export's summary says so). Nil when there are none. **Of each file as it was
    /// made** (`Line.withoutLUT`, recorded when the file started), never of the library as it is now: a LUT removed after
    /// the batch said the batch lacked it (2026-11-25). (`library` is no longer read; kept for the page's call.)
    @MainActor func missingLUTLine(_ library: FrameCatalog, luts: LUTLibrary = .shared) -> String? {
        let names = lines.compactMap { l -> String? in
            guard case .saved = l.state else { return nil }
            #if DEBUG
            if Self.brokenSummary {
                // The rule before 2026-11-25: the library as it is now.
                guard let id = l.frameID, let f = library.frame(id) else { return nil }
                let a = f.edit.drawnAdjustments
                guard a.enabled, let ref = a.lut, ref.acts, luts.isMissing(ref) else { return nil }
                return l.name
            }
            #endif
            return l.withoutLUT != nil ? l.name : nil
        }
        guard !names.isEmpty else { return nil }
        return names.count == 1 ? L("\(names[0]) was exported without its LUT, which is missing.")
            : L("\(names.count) pictures were exported without their LUT, which is missing: \(LUTWords.names(names)).")
    }

    #if DEBUG
    /// `tools/lut_check.sh --self-test`'s `summary`: the summary read from the library as it is now (before 2026-11-25).
    nonisolated(unsafe) static var brokenSummary = false
    #endif
}

/// Names and sentences put together as the app's language writes them (2026-11-25: the Chinese read "Portra warm, Night
/// blue。 使用它的照片…", an English comma between the names and a space after the full stop).
@MainActor
enum LUTWords {
    private static var latin: Bool { Language.shared.current == .english }
    /// "Portra warm, Night blue"; "Portra warm、Night blue" in Chinese and Japanese.
    static func names(_ list: [String]) -> String { list.joined(separator: latin ? ", " : "、") }
    /// Sentences one after the other: a space between them in English, none after "。".
    static func sentences(_ parts: [String]) -> String { parts.joined(separator: latin ? " " : "") }
}
