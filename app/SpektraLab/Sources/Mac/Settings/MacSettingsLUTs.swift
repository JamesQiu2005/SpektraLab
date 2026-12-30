//  MacSettingsLUTs.swift — the library owns organization and file operations.
//  This page never chooses a table for a picture. The editor keeps its history.

import SwiftUI
import UIKit

struct MacSettingsLUTs: View {
    let reference: LUTReference?
    @Environment(AppServices.self) private var model
    @Environment(AppRouter.self) private var router
    private var library: LUTLibrary { .shared }
    private var current: LUTReference? {
        if let reference { return reference }
        guard let f = model.library.selected else { return nil }
        return model.openSession(f.id)?.shownAdjustments.lut ?? f.edit.adjustments.lut
    }

    private enum Pane { case library, adobe, report }
    private enum Folder: Hashable {
        case imported, adobe, named(String)
        var title: String {
            switch self {
            case .imported: L("Imported", as: "a LUT file's outcome")
            case .adobe: L("Adobe Looks")
            case .named(let name): name
            }
        }
        init(_ a: LUTAsset) {
            if let group = a.group { self = .named(group) }
            else { self = a.isAdobe ? .adobe : .imported }
        }
    }
    private enum Filter: Hashable {
        case all, favorites, missing, imported, adobe, group(String)
        var title: String {
            switch self {
            case .all: L("All LUTs")
            case .favorites: L("Favorites")
            case .missing: L("Missing")
            case .imported: L("Imported", as: "a LUT file's outcome")
            case .adobe: L("Adobe Looks")
            case .group(let name): name
            }
        }
        func includes(_ a: LUTAsset, present: Set<String>) -> Bool {
            switch self {
            case .all: true
            case .favorites: a.favorite
            case .missing: !present.contains(a.id)
            case .imported: !a.isAdobe
            case .adobe: a.isAdobe
            case .group(let name): a.group == name
            }
        }
    }
    @State private var pane: Pane = .library
    @State private var looksScope: LUTDiscovery.Scope = .compatible
    @State private var filter: Filter = .all
    @State private var collapsed = Set<Folder>()
    @State private var selected: String?
    @State private var query = ""
    @State private var organizing = false
    @State private var checked = Set<String>()
    @State private var namingBatch = false
    @State private var moving = false
    @State private var removing: LUTAsset?
    @State private var editing: Edit?
    @State private var draft = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var draftFocused: Bool
    private enum Edit { case name, group }
    private var canWrite: Bool { library.loaded && library.canWrite && !library.importing }
    private var canImport: Bool { canWrite && !library.looking && library.removeRefusal?() == nil }
    private var hasReport: Bool { !library.outcomes.isEmpty }
    private var orphan: LUTReference? {
        guard library.loaded, let ref = current, library.asset(ref.id) == nil else { return nil }
        return ref
    }
    private var separator: some View { Rectangle().fill(Theme.wall).frame(height: 1) }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            separator
            status
            switch pane {
            case .library: browser
            case .adobe: adobe
            case .report: report
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.background)
        .font(MacMetric.font(13)).foregroundStyle(Theme.text)
        .macSettingsItem("Manage LUTs…")
        .macPageActions(cancelEnabled: removing == nil) {
            if namingBatch { namingBatch = false }
            else if organizing { stopOrganizing() }
            else if editing != nil { editing = nil }
            else if !query.isEmpty { query = "" }
            else if searchFocused { searchFocused = false }
            else if pane != .library { pane = .library }
            else { router.dismissCover() }
        }
        .onAppear { selected = current?.id }
        .onChange(of: pane) { _, _ in editing = nil; searchFocused = false; stopOrganizing() }
        .onChange(of: selected) { _, _ in editing = nil }
        .onChange(of: library.groups) { _, groups in
            if case .group(let name) = filter, !groups.contains(name) { filter = .all }
        }
        .alert(item: $removing) { a in
            Alert(title: Text(L("Remove “\(a.name)”?")),
                  message: Text(LUTSettings.removeLine(for: a, presets: model.editPresets, combinations: model.presets.presets)),
                  primaryButton: .destructive(Text(L("Remove"))) { Task { await library.remove(a.id) } },
                  secondaryButton: .cancel(Text(L("Cancel"))))
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: Self.drive)) { n in
            switch n.object as? String {
            case "import": startImport()
            case "library": pane = .library
            case "report": pane = .report
            case "adobe": pane = .adobe
            case "compatible": looksScope = .compatible
            case "skipped": looksScope = .skipped
            case "all-looks": looksScope = .all
            case "favorites": filter = .favorites
            case "organize":
                filter = .all
                organizing = true
                checked = Set(library.assets.prefix(3).map(\.id))
            case "move": batchMove("Studio tests")
            default: break
            }
        }
        #endif
    }

    #if DEBUG
    static let drive = Notification.Name("spk.drive.lut.settings")
    static var inspectedID: String?
    struct VisibleLooks: Equatable {
        let scope: LUTDiscovery.Scope
        let keys: [String]
        let skipped: Int
        let available: Int
        let installed: Int
    }
    static var visibleLooks: VisibleLooks?
    #endif

    private var toolbar: some View {
        HStack(spacing: MacMetric.pt(14)) {
            tab(.library, L("LUTs"), "square.stack.3d.up")
            tab(.adobe, L("Adobe Looks"), "doc.text.magnifyingglass")
            if hasReport { tab(.report, L("Import Report"), "list.bullet.rectangle") }
            Spacer(minLength: 0)
            if pane != .adobe {
                Button { startImport() } label: { Label(L("Import LUT…"), systemImage: "plus") }
                    .buttonStyle(MacSettingsButtonStyle(kind: .primary))
                    .disabled(!canImport)
                    .accessibilityIdentifier("luts.import")
            }
        }
        .padding(.horizontal, MacMetric.pt(16))
        .padding(.vertical, MacMetric.pt(8))
    }

    private func tab(_ destination: Pane, _ title: String, _ symbol: String) -> some View {
        let active = pane == destination
        return Button { pane = destination } label: {
            ViewThatFits(in: .horizontal) {
                Text(title).fixedSize()
                // Keep the source name legible in a narrow Settings window
                // even when a translation needs more room than the tab.
                if destination == .adobe { Text(verbatim: "Adobe").fixedSize() }
                Image(systemName: symbol)
            }
            .font(MacMetric.font(14, active ? .semibold : .medium))
            .foregroundStyle(active ? Theme.text : Theme.secondaryText)
            .padding(.vertical, MacMetric.pt(5))
            .overlay(alignment: .bottom) {
                if active { Rectangle().fill(Theme.accent).frame(height: MacMetric.pt(2)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private var status: some View {
        if library.importing {
            HStack {
                ProgressView(value: Double(library.progress), total: Double(max(1, library.total)))
                Text(L("Read \(library.progress) of \(library.total)")).monospacedDigit()
                if library.installingLooks {
                    Button(L("Cancel the install")) { library.stopInstalling() }.buttonStyle(MacSettingsButtonStyle())
                }
            }.padding(MacMetric.pt(12))
        } else if let error = library.error ?? library.removeRefusal?() {
            HStack {
                Text(error)
                Spacer()
                if library.error != nil {
                    Button(L("Dismiss")) { library.error = nil }.buttonStyle(MacSettingsButtonStyle())
                }
            }.padding(MacMetric.pt(12))
        } else if pane == .library, library.outcomes.contains(where: \.refused) {
            HStack {
                summary
                Spacer()
                Button { library.dismissOutcomes() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel(L("Dismiss"))
            }
            .padding(.horizontal, MacMetric.pt(16)).padding(.vertical, MacMetric.pt(6))
            .background(Theme.panel)
        }
    }

    private var summary: some View {
        let accepted = library.outcomes.lazy.filter { !$0.refused }.count
        return Text(L("Imported", as: "a LUT file's outcome") + " \(accepted)" + Fmt.dot
                  + L("Skipped") + " \(library.outcomes.count - accepted)")
            .font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText)
    }

    private func startImport(restoring id: String? = nil) {
        guard canImport else { return }
        Task {
            guard let urls = await LUTImportPanel.choose(), !urls.isEmpty else { return }
            // Opening a file never opens a second dialog and never touches the current edit.
            let results = await library.importFiles(urls, restoring: id)
            for result in results {
                switch result.result {
                case .added(let a), .restored(let a):
                    filter = .all; query = ""; collapsed.remove(Folder(a))
                    selected = a.id; pane = .library
                    return
                case .refused: continue
                }
            }
            if !results.isEmpty { pane = .report }
        }
    }

    // The list and inspector scroll independently. A narrow window puts the inspector
    // below the list instead of squeezing names between two sidebars.
    private var browser: some View {
        let rows = library.choiceIndex.matching(query).filter { filter.includes($0, present: library.present) }
        let sections = Dictionary(grouping: rows, by: Folder.init)
        let folders = ([Folder.imported, .adobe] + library.groups.map(Folder.named)).filter { sections[$0] != nil }
        let visible = folders.flatMap { collapsed.contains($0) ? [] : sections[$0] ?? [] }
        let recovery = orphan.flatMap { ref in
            (filter == .all || filter == .missing) && (query.isEmpty || ref.name.localizedStandardContains(query)) ? ref : nil
        }
        let selectedRow = visible.first(where: { $0.id == selected })
        let selection = selectedRow ?? (recovery == nil ? visible.first : nil)
        return GeometryReader { geo in
            let wide = geo.size.width >= MacMetric.pt(580)
            let split: AnyLayout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            split {
                VStack(spacing: 0) {
                    filters
                    if organizing { batchControls(visible) }
                    if !library.loaded {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        catalogue(folders, sections, visible, selection?.id, recovery)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                if let selection, !organizing {
                    Rectangle().fill(Theme.wall).frame(width: wide ? 1 : nil, height: wide ? nil : 1)
                    ScrollView {
                        details(selection)
                            .padding(MacMetric.pt(16))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(selection.id)
                    .frame(width: wide ? min(geo.size.width * 0.4, MacMetric.pt(360)) : nil,
                           height: wide ? nil : geo.size.height * 0.41)
                    .background(Theme.panel)
                }
            }
            #if DEBUG
            .onChange(of: rows.map(\.id), initial: true) { _, ids in LUTToolShown.managerRows = ids }
            .onChange(of: organizing ? nil : selection?.id, initial: true) { _, id in Self.inspectedID = id }
            #endif
        }
    }

    private var filters: some View {
        HStack(spacing: MacMetric.pt(10)) {
            Menu {
                ForEach([Filter.all, .favorites, .missing, .imported, .adobe], id: \.self) { category in
                    filterAction(category)
                }
                if !library.groups.isEmpty {
                    Divider()
                    ForEach(library.groups, id: \.self) { name in filterAction(.group(name)) }
                }
            } label: {
                HStack(spacing: MacMetric.pt(4)) {
                    Text(filter.title).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(MacMetric.font(10, .semibold))
                }
                .font(MacMetric.font(13, .medium)).frame(minHeight: MacMetric.pt(26))
            }
            .buttonStyle(.plain).accessibilityLabel(L("Filter")).accessibilityValue(filter.title)
            .frame(maxWidth: MacMetric.pt(112), alignment: .leading)
            HStack(spacing: MacMetric.pt(6)) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
                TextField(L("Search LUTs"), text: $query, prompt: Text(L("Search LUTs")).foregroundColor(Theme.secondaryText))
                    .textFieldStyle(.plain).focused($searchFocused)
                    .onSubmit { searchFocused = false }
                    .accessibilityIdentifier("luts.search")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(L("Clear Search"))
                }
            }
            .padding(.horizontal, MacMetric.pt(8)).frame(height: MacMetric.pt(26))
            .background(Theme.card, in: RoundedRectangle(cornerRadius: MacMetric.pt(5)))
            if !library.assets.isEmpty {
                Button(organizing ? L("Cancel") : L("Select LUTs")) {
                    if organizing { stopOrganizing() }
                    else { editing = nil; organizing = true }
                }
                .buttonStyle(MacSettingsButtonStyle())
                .disabled(!canWrite || moving)
                .accessibilityIdentifier("luts.organize")
            }
        }
        .padding(.horizontal, MacMetric.pt(12)).padding(.vertical, MacMetric.pt(9))
        .onChange(of: query) { _, _ in collapsed.removeAll(); editing = nil }
    }

    private func stopOrganizing() {
        organizing = false
        checked.removeAll()
        namingBatch = false
    }

    private func batchControls(_ visible: [LUTAsset]) -> some View {
        let ids = Set(visible.map(\.id))
        let all = !ids.isEmpty && ids.isSubset(of: checked)
        let count = checked.count
        let adobeOnly = !checked.isEmpty && visible.allSatisfy { !checked.contains($0.id) || $0.isAdobe }
        return HStack(spacing: MacMetric.pt(10)) {
            if namingBatch {
                TextField(L("Group"), text: $draft).textFieldStyle(.roundedBorder)
                    .focused($draftFocused).onAppear { draftFocused = true }
                    .onSubmit { batchMove(draft) }
                Button(L("Save")) { batchMove(draft) }
                    .buttonStyle(MacSettingsButtonStyle(kind: .primary))
                    .disabled(!validDraft || checked.isEmpty)
                Button(L("Cancel")) { namingBatch = false }.buttonStyle(MacSettingsButtonStyle())
            } else {
                Button(all ? L("Clear Selection") : L("Select Visible")) { checked = all ? [] : ids }
                    .buttonStyle(MacSettingsButtonStyle()).disabled(ids.isEmpty)
                Text(L("Selected LUTs") + " " + count.formatted()).monospacedDigit()
                Spacer(minLength: 0)
                Menu {
                    Button(L("New Group…")) { draft = ""; namingBatch = true }
                    if adobeOnly { Button(L("Automatic Grouping")) { batchMove(nil, automatic: true) } }
                    Button(L("No Group")) { batchMove(nil) }
                    if !library.groups.isEmpty {
                        Divider()
                        ForEach(library.groups, id: \.self) { name in
                            Button(name) { batchMove(name) }
                        }
                    }
                } label: {
                    Label(L("Move to Group"), systemImage: "folder")
                }
                .buttonStyle(MacSettingsButtonStyle(kind: .primary))
                .disabled(checked.isEmpty)
                .accessibilityIdentifier("luts.batch.group")
            }
        }
        .padding(.horizontal, MacMetric.pt(12)).padding(.bottom, MacMetric.pt(9))
        .disabled(!canWrite || moving)
        .onChange(of: ids) { _, visibleIDs in
            // A changed search, filter or folded group never moves hidden rows.
            checked.formIntersection(visibleIDs)
            if checked.isEmpty { namingBatch = false }
        }
    }

    private var validDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.count <= 80
    }

    private func batchMove(_ name: String?, automatic: Bool = false) {
        guard !moving, !checked.isEmpty, canWrite, !namingBatch || validDraft else { return }
        let ids = checked
        let first = library.assets.first { ids.contains($0.id) }?.id
        moving = true
        Task {
            defer { moving = false }
            guard await library.setGroup(ids, name, automatic: automatic) else { return }
            stopOrganizing()
            query = ""
            filter = .all
            collapsed.removeAll()
            selected = first
        }
    }

    private func filterAction(_ category: Filter) -> some View {
        Button { filter = category; collapsed.removeAll() } label: {
            if filter == category { Label(category.title, systemImage: "checkmark") }
            else { Text(category.title) }
        }
    }

    private struct Position: Equatable {
        let id: String?
        let folder: Folder?
        let organizing: Bool
    }

    private func catalogue(_ folders: [Folder], _ sections: [Folder: [LUTAsset]], _ visible: [LUTAsset],
                           _ active: String?, _ recovery: LUTReference?) -> some View {
        let position = Position(id: active, folder: active.flatMap { library.asset($0).map(Folder.init) }, organizing: organizing)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    if let recovery {
                        VStack(alignment: .leading, spacing: MacMetric.pt(8)) {
                            Text(L("Missing: \(recovery.name)")).foregroundStyle(Theme.danger)
                            Button(L("Reimport LUT…")) { startImport(restoring: recovery.id) }
                            Button(L("Restore from Adobe Looks")) { library.installLooks(restoring: recovery.id) }
                        }
                        .buttonStyle(MacSettingsButtonStyle()).disabled(!canImport)
                        .padding(MacMetric.pt(14))
                        .accessibilityIdentifier("luts.recover")
                    }
                    if folders.isEmpty && recovery == nil {
                        VStack(spacing: MacMetric.pt(12)) {
                            Image(systemName: "cube.transparent").font(MacMetric.font(30))
                            Text(library.assets.isEmpty ? L("No LUTs yet") : L("No matching LUTs"))
                            if library.assets.isEmpty {
                                Text(L("Import a 3D .cube file or find compatible tables in Adobe Looks."))
                                    .multilineTextAlignment(.center)
                            }
                        }
                        .foregroundStyle(Theme.secondaryText).padding(MacMetric.pt(20))
                        .frame(maxWidth: .infinity).accessibilityIdentifier("luts.empty")
                    }
                    ForEach(folders, id: \.self) { folder in
                        let rows = sections[folder] ?? []
                        Section {
                            if !collapsed.contains(folder) {
                                ForEach(rows) { asset in
                                    row(asset, active == asset.id).id(asset.id)
                                }
                            }
                        } header: {
                            folderHeader(folder, count: rows.count)
                        }
                    }
                }
            }
            // A move can carry the same selected ID hundreds of rows away.
            // Scroll on a folder change or when leaving multi-select, too.
            .onChange(of: position, initial: true) { _, target in
                editing = nil
                if !target.organizing, let id = target.id { proxy.scrollTo(id, anchor: .center) }
            }
            .background {
                ForEach([-1, 1], id: \.self) { step in
                    MacKeyRegistration(specs: [.init(input: step < 0 ? UIKeyCommand.inputUpArrow : UIKeyCommand.inputDownArrow)],
                                       title: L("LUTs"), enabled: !organizing && editing == nil && removing == nil && !visible.isEmpty) {
                        guard !visible.isEmpty else { return }
                        let index = visible.firstIndex { $0.id == active } ?? 0
                        selected = visible[max(0, min(visible.count - 1, index + step))].id
                    }
                    .frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }
        }
    }

    private func folderHeader(_ folder: Folder, count: Int) -> some View {
        let closed = collapsed.contains(folder)
        return Button {
            if closed { collapsed.remove(folder) } else { collapsed.insert(folder) }
        } label: {
            HStack(spacing: MacMetric.pt(7)) {
                Image(systemName: closed ? "chevron.right" : "chevron.down")
                    .font(MacMetric.font(10, .bold)).frame(width: MacMetric.pt(10))
                Image(systemName: "folder")
                Text(folder.title).lineLimit(1).font(MacMetric.font(13, .semibold))
                Spacer(minLength: 0)
                Text(String(count)).font(MacMetric.font(12)).monospacedDigit().foregroundStyle(Theme.secondaryText)
            }
            .padding(.horizontal, MacMetric.pt(13)).frame(minHeight: MacMetric.pt(29))
            .background(Theme.panel).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(.isHeader)
        .accessibilityValue(closed ? L("Collapsed") : L("Expanded"))
    }

    private func row(_ a: LUTAsset, _ inspected: Bool) -> some View {
        let active = organizing ? checked.contains(a.id) : inspected
        let available = library.present.contains(a.id)
        return HStack(spacing: MacMetric.pt(7)) {
            Button {
                if organizing {
                    if active { checked.remove(a.id) } else { checked.insert(a.id) }
                } else { selected = a.id }
            } label: {
                HStack(spacing: MacMetric.pt(6)) {
                    if organizing { Image(systemName: active ? "checkmark.square.fill" : "square") }
                    Text(a.name).font(MacMetric.font(13, active ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if !available {
                        Text(L("Missing")).font(MacMetric.font(12, .medium))
                            .foregroundStyle(active ? Theme.onSelection : Theme.danger)
                    } else if library.choiceIndex.ambiguous.contains(a.id) {
                        Text(String(a.id.prefix(8))).font(MacMetric.font(11)).monospaced()
                    }
                }
                .frame(minHeight: MacMetric.pt(28)).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("luts.row")
            .help(a.name + Fmt.dot + (a.file ?? a.detail))
            Button { Task { await library.setFavorite(a.id, !a.favorite) } } label: {
                Image(systemName: a.favorite ? "star.fill" : "star")
                    .font(MacMetric.font(13, .medium))
                    .foregroundStyle(active ? Theme.onSelection : a.favorite ? Theme.accent : Theme.secondaryText)
                    .frame(width: MacMetric.pt(26), height: MacMetric.pt(26)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canWrite)
            .accessibilityLabel((a.favorite ? L("Remove Favorite") : L("Favorite")) + Fmt.dot + a.name)
        }
        .padding(.leading, MacMetric.pt(26)).padding(.trailing, MacMetric.pt(5))
        .foregroundStyle(active ? Theme.onSelection : Theme.text)
        .background(active ? Theme.selection : Color.clear, in: RoundedRectangle(cornerRadius: MacMetric.pt(5)))
        .padding(.horizontal, MacMetric.pt(6))
    }

    private func details(_ a: LUTAsset) -> some View {
        VStack(alignment: .leading, spacing: MacMetric.pt(13)) {
            Text(a.name).font(MacMetric.font(17, .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("luts.selected")
            if !library.present.contains(a.id) {
                Text(L("Missing: \(a.name)")).foregroundStyle(Theme.danger)
                if a.isAdobe {
                    Button(L("Restore from Adobe Looks")) { library.installLooks(restoring: a.id) }
                        .buttonStyle(MacSettingsButtonStyle()).disabled(!canImport)
                } else {
                    Button(L("Reimport LUT…")) { startImport(restoring: a.id) }
                        .buttonStyle(MacSettingsButtonStyle()).disabled(!canImport)
                }
            }
            VStack(alignment: .leading, spacing: MacMetric.pt(4)) {
                Text(L("File name")).font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText)
                Text(a.file ?? (a.isAdobe ? L("Adobe Looks") : ".cube"))
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(a.detail).foregroundStyle(Theme.secondaryText)
            }
            separator
            if let editing {
                entry(editing, for: a)
            } else {
                Menu {
                    Button(L("New Group…")) { begin(.group, a) }
                    if a.automaticGroup != nil {
                        Button { move(a, to: nil, automatic: true) } label: {
                            if a.isAutomatic { Label(L("Automatic Grouping"), systemImage: "checkmark") }
                            else { Text(L("Automatic Grouping")) }
                        }
                    }
                    Button(L("No Group")) { move(a, to: nil) }
                    if !library.groups.isEmpty {
                        Divider()
                        ForEach(library.groups, id: \.self) { group in
                            Button { move(a, to: group) } label: {
                                if group == a.group && !a.isAutomatic { Label(group, systemImage: "checkmark") } else { Text(group) }
                            }
                        }
                    }
                } label: {
                    HStack {
                        Image(systemName: "folder")
                        Text(a.group ?? L("No Group")).lineLimit(2)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").font(MacMetric.font(11))
                    }
                    .frame(minHeight: MacMetric.pt(24)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!canWrite)
                .accessibilityLabel(L("Group")).accessibilityValue(a.group ?? L("No Group"))
                HStack {
                    Button(L("Rename")) { begin(.name, a) }
                        .buttonStyle(MacSettingsButtonStyle()).disabled(!canWrite)
                    Button(L("Remove"), role: .destructive) { removing = a }
                        .buttonStyle(MacSettingsButtonStyle(kind: .destructive)).disabled(!canImport)
                }
            }
            separator
            if a.isAdobe {
                Text(L("Only the embedded RGB table is used. Camera transforms and other adjustments are excluded."))
                    .font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                DisclosureGroup(L("Advanced")) {
                    VStack(alignment: .leading, spacing: MacMetric.pt(8)) {
                        Picker(L("Encoding"), selection: Binding(get: { a.encoding }, set: { value in
                            Task { await library.setEncoding(a.id, value) }
                        })) {
                            ForEach(LUTEncoding.cubeChoices) { e in Text(e.title).tag(e) }
                        }
                        .pickerStyle(.menu).disabled(!canImport)
                        .accessibilityIdentifier("luts.encoding")
                        Text(L("Use the same input and output space. Rec. 709 uses gamma 2.4. Log conversions are unsupported."))
                        Text(L("Changing the encoding affects all pictures using this LUT."))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func begin(_ edit: Edit, _ a: LUTAsset) {
        draft = edit == .name ? a.name : ""
        editing = edit
    }

    private func move(_ a: LUTAsset, to name: String?, automatic: Bool = false) {
        query = ""
        if case .group = filter { filter = .all }
        if let name { collapsed.remove(.named(name)) }
        selected = a.id
        Task { await library.setGroup([a.id], name, automatic: automatic) }
    }

    private func entry(_ edit: Edit, for a: LUTAsset) -> some View {
        let valid = validDraft
        func save() {
            guard valid, canWrite else { return }
            let value = draft
            editing = nil
            if edit == .name { Task { await library.rename(a.id, to: value) } }
            else { move(a, to: value) }
        }
        return VStack(alignment: .leading, spacing: MacMetric.pt(8)) {
            TextField(edit == .name ? L("Name") : L("Group"), text: $draft)
                .textFieldStyle(.roundedBorder).focused($draftFocused)
                .onAppear { draftFocused = true }
                .onSubmit(save)
            HStack {
                Button(L("Save"), action: save).buttonStyle(MacSettingsButtonStyle(kind: .primary)).disabled(!valid || !canWrite)
                Button(L("Cancel")) { editing = nil }.buttonStyle(MacSettingsButtonStyle())
            }
        }
    }

    // Keep discovery, installation and inspection separate. Changing tabs or
    // filters never reads the Adobe folders or adds a table to the library.
    private var adobe: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let scan = library.scan {
                let report = LUTDiscovery.Report(scan, present: library.present)
                VStack(alignment: .leading, spacing: MacMetric.pt(8)) {
                    HStack {
                        Text(L("Look profiles found on this Mac: \(scan.count)"))
                            .font(MacMetric.font(14, .semibold)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if library.looking { ProgressView().controlSize(.small) }
                        Button { scanLooks() } label: {
                            Image(systemName: "arrow.clockwise").frame(width: MacMetric.pt(24), height: MacMetric.pt(24))
                        }
                        .buttonStyle(.plain).disabled(library.looking || library.importing)
                        .accessibilityLabel(L("Find Adobe Looks")).help(L("Find Adobe Looks"))
                        .accessibilityIdentifier("luts.looks.find")
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            scanSummary(report).fixedSize()
                            Spacer(minLength: MacMetric.pt(12))
                            installButton(report)
                        }
                        VStack(alignment: .leading, spacing: MacMetric.pt(6)) {
                            scanSummary(report)
                            installButton(report)
                        }
                    }
                    if !report.available.isEmpty { supportLine }
                    scopeControl(report)
                }
                .padding(.horizontal, MacMetric.pt(16)).padding(.vertical, MacMetric.pt(10))
                separator
                scanList(report)
            } else {
                VStack(alignment: .leading, spacing: MacMetric.pt(12)) {
                    supportLine
                    HStack {
                        Button(L("Find Adobe Looks")) { scanLooks() }
                            .buttonStyle(MacSettingsButtonStyle(kind: .primary))
                            .disabled(library.looking || library.importing)
                            .accessibilityIdentifier("luts.looks.find")
                        if library.looking { ProgressView().controlSize(.small) }
                    }
                }.padding(MacMetric.pt(16))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onDisappear { looksScope = .compatible }
    }

    private func scanLooks() {
        looksScope = .compatible
        library.findLooks()
    }

    private var supportLine: some View {
        Text(L("Only compatible embedded RGB tables are installed. Other effects are skipped. The original files stay in place."))
            .font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
    }

    private func scanSummary(_ report: LUTDiscovery.Report) -> some View {
        Text(L("Available to Import") + " \(report.available.count)" + Fmt.dot + L("In Library") + " \(report.installed.count)")
            .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("luts.looks.summary")
    }

    @ViewBuilder private func installButton(_ report: LUTDiscovery.Report) -> some View {
        if !report.available.isEmpty, looksScope != .skipped {
            Button(L("Import All Available (\(report.available.count))")) { library.installLooks() }
                .buttonStyle(MacSettingsButtonStyle(kind: .primary)).disabled(!canImport)
                .accessibilityIdentifier("luts.looks.install")
        }
    }

    private func scopeControl(_ report: LUTDiscovery.Report) -> some View {
        func title(_ scope: LUTDiscovery.Scope) -> String {
            switch scope {
            case .compatible: L("Compatible RGB tables") + " \(report.available.count + report.installed.count)"
            case .skipped: L("Skipped") + " \(report.skipped.count)"
            case .all: L("All") + " \(report.all.count)"
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: MacMetric.pt(18)) {
                ForEach(LUTDiscovery.Scope.allCases, id: \.self) { scope in
                    let active = looksScope == scope
                    Button(title(scope)) { looksScope = scope }
                        .buttonStyle(.plain)
                        .font(MacMetric.font(13, active ? .semibold : .regular))
                        .foregroundStyle(active ? Theme.accent : Theme.secondaryText)
                        .underline(active)
                        .padding(.vertical, MacMetric.pt(4))
                        .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .fixedSize()
            Menu {
                ForEach(LUTDiscovery.Scope.allCases, id: \.self) { scope in
                    Button { looksScope = scope } label: {
                        if scope == looksScope { Label(title(scope), systemImage: "checkmark") }
                        else { Text(title(scope)) }
                    }
                }
            } label: {
                HStack {
                    Text(title(looksScope)).font(MacMetric.font(13, .semibold))
                    Image(systemName: "chevron.down")
                }
                .frame(minHeight: MacMetric.pt(24))
            }.buttonStyle(.plain)
        }
        .accessibilityIdentifier("luts.looks.filter")
    }

    private func scanList(_ report: LUTDiscovery.Report) -> some View {
        let rows = report.rows(looksScope)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: MacMetric.pt(10)) {
                if rows.isEmpty {
                    Text(L("No matching LUTs")).foregroundStyle(Theme.secondaryText)
                }
                ForEach(rows) { item in
                    let source = item.url.lastPathComponent
                    let name = item.idForInstall.flatMap { library.asset($0)?.name } ??
                        item.url.deletingPathExtension().lastPathComponent
                    reportRow(looksScope == .compatible ? name : source, scanStatus(item))
                        .help(source).accessibilityIdentifier("luts.looks.row")
                }
            }
            .padding(MacMetric.pt(16)).frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(looksScope)
        #if DEBUG
        .onChange(of: VisibleLooks(scope: looksScope, keys: rows.compactMap(\.idForInstall),
                                   skipped: rows.filter { $0.refusal != nil }.count,
                                   available: report.available.count, installed: report.installed.count),
                  initial: true) { _, shown in Self.visibleLooks = shown }
        #endif
    }

    private func scanStatus(_ item: LUTDiscovery) -> String {
        if case .duplicate(let name)? = item.refusal { return L("Same RGB table as \(name)") }
        if let why = item.refusal { return why.line }
        return item.idForInstall.map(library.present.contains) == true ? L("In Library") : L("Available to Import")
    }

    private var report: some View {
        VStack(spacing: 0) {
            HStack {
                summary
                Spacer()
                Button(L("Dismiss")) { pane = .library; library.dismissOutcomes() }
                    .buttonStyle(MacSettingsButtonStyle())
            }
            .padding(MacMetric.pt(16))
            separator
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MacMetric.pt(12)) {
                    ForEach(library.outcomes) { result in reportRow(result.file, result.line) }
                }
                .padding(MacMetric.pt(16))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reportRow(_ name: String, _ line: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).fixedSize()
                Spacer(minLength: MacMetric.pt(14))
                Text(line).foregroundStyle(Theme.secondaryText).fixedSize()
            }
            VStack(alignment: .leading, spacing: MacMetric.pt(3)) {
                Text(name)
                Text(line).foregroundStyle(Theme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
