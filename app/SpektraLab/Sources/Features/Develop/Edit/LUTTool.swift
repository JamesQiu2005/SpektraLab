//  LUTTool.swift — selecting a managed LUT is an edit. Browsing or organizing
//  the library is not. Settings › LUTs owns import, recovery and reports.
//  A missing or paused LUT keeps its reference. See Layer2LUT for HDR handling.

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
            if let window = MacWindow.main?.keyWindow,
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

/// Choosing and bypassing remain separate. A missing reference belongs to the
/// photograph until the user explicitly clears or replaces it.
struct LUTToolControls: View {
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model
    private var library: LUTLibrary { .shared }
    @State private var locate = 0

    var body: some View {
        let ref = session.shownAdjustments.lut
        let state = library.state(of: ref)
        #if DEBUG
        let _ = LUTToolShown.record(LUTToolShown(session: session, library: library))
        #endif
        VStack(alignment: .leading, spacing: 6) {
            if library.loaded && library.present.isEmpty && ref == nil {
                HStack(spacing: 8) {
                    Button(action: importFirst) {
                        Label(L("Import LUT…"), systemImage: "plus")
                            .frame(minHeight: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.accent)
                    .font(Theme.Font.ui(12.5, .semibold))
                    .disabled(library.importing || library.looking || !library.canWrite || session.exportHolds())
                    .accessibilityIdentifier("edit.lut.import")
                    Spacer(minLength: 0)
                    if library.importing { ProgressView().controlSize(.small) }
                    LUTManageButton(action: manage)
                }
            } else {
                HStack(spacing: 8) {
                    SpkToggle(isOn: Binding(get: { ref?.on ?? false }, set: {
                        session.cancelLUTAudition()
                        session.switchLUT($0)
                    }), size: .compact)
                        .rowEnabled(ref != nil)
                        .accessibilityLabel(L("LUT"))
                        .accessibilityIdentifier("edit.lut.on")
                    switch state {
                    case .missing(let name):
                        // The edit still points at this file. Keep its name and
                        // one recovery action. File errors belong in Settings.
                        Button(action: manage) {
                            Label {
                                Text(name).lineLimit(1).truncationMode(.middle)
                            } icon: {
                                Image(systemName: "questionmark.folder")
                            }
                            .frame(minHeight: 26).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                        .help(L("Missing: \(name)") + Fmt.dot + L("Reimport LUT…"))
                        .accessibilityLabel(L("Missing: \(name)"))
                        .accessibilityHint(L("Reimport LUT…"))
                        .accessibilityIdentifier("edit.lut.missing")
                    case .available(let asset):
                        Button { locate += 1 } label: {
                            Text(asset.name).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.plain).help(asset.name + Fmt.dot + L("Show Selected LUT"))
                        .accessibilityIdentifier("edit.lut.choice")
                    case .loading(let name): Text(name)
                    case .none: Text(L("None")).foregroundStyle(Theme.secondaryText)
                    }
                    Spacer(minLength: 0)
                    if ref != nil {
                        Button(L("Clear")) { select(nil) }
                            .buttonStyle(.plain).foregroundStyle(Theme.secondaryText)
                            .fixedSize().frame(minHeight: 26)
                            .accessibilityIdentifier(library.isMissing(ref) ? "edit.lut.missing.remove" : "edit.lut.none")
                    }
                }
                .font(Theme.Font.ui(12.5, .medium)).foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true).frame(minHeight: 26)
                EditSlider(title: L("Intensity"), value: Binding(
                    get: { ref?.intensity ?? LUTReference.intensityRange.upperBound },
                    set: { v in session.moveEdit { if $0.lut != nil { $0.lut?.intensity = min(max(v, 0), 100) } } }),
                    range: LUTReference.intensityRange, rest: 100, text: { "\(Int($0.rounded())) %" }, detentAtRest: true,
                    editing: {
                        if $0 { session.cancelLUTAudition(); session.beganEdit() }
                        else { session.endedEdit() }
                    })
                    .rowEnabled(ref != nil)
                    .accessibilityIdentifier("edit.lut.intensity")
                if ref != nil, session.edit.holdsLUTForHDR {
                    Text(L("Not applied to an HDR picture"))
                        .font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("edit.lut.hdr")
                }
                if library.loaded && !library.present.isEmpty {
                    LUTBrowser(session: session, selected: ref?.id, locate: locate, manage: manage, select: select)
                        .id(session.frameID)
                } else if !library.loaded {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .coordinateSpace(name: LUTBrowser.toolSpace)
        .onDisappear { session.endedEdit() }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: LUTToolShown.browse)) { note in
            if note.object as? String == "import", library.present.isEmpty { importFirst() }
            if note.object as? String == "settings" { manage() }
        }
        #endif
    }

    private func manage() {
        session.cancelLUTAudition()
        LUTSettings.open(model.router, reference: session.shownAdjustments.lut)
    }

    /// The first import uses Finder directly. Populating the library must not
    /// apply the first file or change the picture under an open file panel.
    private func importFirst() {
        guard !session.exportHolds(), !library.importing, !library.looking, library.canWrite else { return }
        Task {
            guard let files = await LUTImportPanel.choose(), !files.isEmpty else { return }
            let outcomes = await library.importFiles(files)
            guard !outcomes.contains(where: { !$0.refused }), session.isHeld,
                  model.openSession(session.frameID) === session, session.surface == .edit,
                  model.router.cover == nil, model.router.sheets.isEmpty else { return }
            manage()
        }
    }

    private func select(_ asset: LUTAsset?) {
        session.cancelLUTAudition()
        guard !session.exportHolds(), session.isHeld, model.openSession(session.frameID) === session else { return }
        guard let asset else { session.chooseLUT(nil); return }
        guard library.present.contains(asset.id), let current = library.asset(asset.id) else { return }
        _ = session.chooseImported(current, askedOn: session.frameID, shownBy: model)
    }
}

extension View {
    /// Catalyst presents sheets in their own coordinate system. Match the app scale
    /// without changing the size of the native navigation bar or its Done button.
    func lutManagementList() -> some View {
        self.font(Theme.Font.ui(14))
            .listSectionSpacing(.compact)
            .environment(\.defaultMinListRowHeight, 38)
            .interfaceScaled(.macPoints)
    }
}

@MainActor enum LUTSettings {
    static func open(_ router: AppRouter, reference: LUTReference? = nil) {
        guard router.cover == nil else { return }
        router.dismissAllSheets()
        SettingsRequest.next = .luts(id: reference?.id, name: reference?.name)
        router.show(.settings)
    }

    /// What Remove says first (DESIGN §7): the presets that use it, by name, and what becomes of the pictures.
    @MainActor static func removeLine(for a: LUTAsset, presets: EditPresetStore, combinations: [LookPreset] = []) -> String {
        let users = presets.presets.filter { $0.groups.contains(.lut) && $0.adjustments.lut?.id == a.id }.map(\.name)
        let combinationsUsing = combinations.filter { $0.lut?.id == a.id }.map(\.name)
        let warning = L("Pictures that use it will be drawn without it and will say so.")
        let pictures = combinationsUsing.isEmpty ? warning : LUTWords.sentences([warning, L("Combinations") + Fmt.dot + LUTWords.names(combinationsUsing)])
        guard !users.isEmpty else { return pictures }
        let used = users.count == 1 ? L("Used by 1 preset: \(users[0]).")
            : L("Used by \(users.count) presets: \(LUTWords.names(users)).")
        return LUTWords.sentences([used, pictures])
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
    @MainActor static var galleryHeight: CGFloat = 0
    @MainActor static var galleryFits = false
    @MainActor static var emptyTextFits = false
    @MainActor static var visibleCursor: String?
    @MainActor static var fittingTiles: Set<String> = []
    @MainActor static var visibleStars: Set<String> = []
    @MainActor static var auditionBadge: String?
    @MainActor static var columns = 0
    @MainActor static var cursor: String?
    static let browse = Notification.Name("spk.drive.lut.browse")
    @MainActor static var choiceRows: [String]?
    @MainActor static var managerRows: [String]?
    @MainActor static var last: LUTToolShown?
    @MainActor static func record(_ s: LUTToolShown) { last = s }
    static let search = Notification.Name("spk.drive.lut.search")
}
#endif

extension MacExportRun {
    /// The export summary's line for the pictures written without their LUT because it is missing (DESIGN §7: the
    /// picture is drawn without it, and the export's summary says so). Nil when there are none. **Of each file as it was
    /// made** (`Line.withoutLUT`, recorded when the file started), never of the library as it is now: a LUT removed after
    /// the batch said the batch lacked it (2026-11-25). (`library` is no longer read; kept for the page's call.)
    @MainActor func missingLUTLine(_ library: FrameCatalog, luts supplied: LUTLibrary? = nil) -> String? {
        #if DEBUG
        let luts = supplied ?? .shared
        #endif
        var missing = MissingLUTPictures()
        for line in lines {
            guard case .saved(let url) = line.state, let id = line.frameID else { continue }
            #if DEBUG
            if Self.brokenSummary {
                // The rule before 2026-11-25: the library as it is now.
                guard let f = library.frame(id) else { continue }
                let a = f.edit.drawnAdjustments
                guard a.enabled, let ref = a.lut, ref.acts, luts.isMissing(ref) else { continue }
                missing.record(id, name: url.lastPathComponent)
                continue
            }
            #endif
            if line.withoutLUT != nil { missing.record(id, name: url.lastPathComponent) }
        }
        let names = missing.names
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
