//  MacSettingsSources.swift — Settings › Library on the Mac (Sources until 2.5.0): the Mac library's sources, managed.
//
//  2.5.0 (design/2.5.0/DESIGN.md §2): the section is **Library / 图库**, third in the sidebar; a row's trailing button
//  is **Open** (it was *Show in Library*: the source selected, then the library), disabled on a source that is not
//  connected, whose state line says why; its menu is Open · Show in Finder · Read Again · (a Capture One catalog's
//  Copy to SpektraLab Catalog…, a copy's Update from Capture One) · Remove from List, the same on a secondary click;
//  and **Folders kept in step** is listed under every SpektraLab catalog or session that keeps any, not only the shown
//  one (`CatalogSourcesStore.keptFolders`). A folder that is not connected is drawn in the danger colour, with
//  **Locate…** at its trailing edge, which opens Locate Missing Originals for that one folder in this window
//  (`MacLocateMissingOriginals.openFolder` → `MacRelink`, Mac/Library/MacRelink.swift).
//
//  On the window, Sources *links* a folder: every picture in it becomes a frame of the library. On the Mac
//  a Capture One catalog linked that way became ~9,600 frames and as many develops (MAC-LIBRARY-DATA.md
//  §6.3), so the Mac's Sources lists what the Mac library (`model.macLibrary`, `MacLibraryData`) reads —
//  the SpektraLab library, SpektraLab catalogs and sessions, Capture One's catalogs and sessions, Finder
//  folders — and manages them with the store's own calls:
//  - *Open Catalog or Folder…* (`open`, the library sidebar's own panel and types);
//  - *New Catalog…* (a save panel, `MacCatalogActions`); on a Capture One catalog *Copy to SpektraLab
//    Catalog…*, and on a copy "Copied from <path> · updated <date>" with *Update Now* (2026-10-24);
//  - while the old app library has frames no catalog took, *Move into a Catalog…* (`MacLibraryMove`);
//  - per source: *Show in Library* (`select(source:)`, then the Library), *Read Again* (`synchronize`),
//    *Show in Finder* (a catalog's package is shown in its folder: opening it would start Capture One),
//    *Remove from List* (`remove(source:)`: nothing on disk is deleted);
//  - its kind, where it is (whole: never cut), its state, its count when known, and for the source the
//    library shows, the folders it keeps in step (`watchedFolders`).
//
//  Folders linked the window's way before the Mac library existed (`FrameCatalog.linkedFolders`) are listed
//  under them while there are any, with the window's own actions (`LinkedFolderMenu`, `LinkedFolderActions`:
//  Check Again, Reconnect…, Unlink…) and *Keep a local copy*. A new folder is never linked that way here.

import SwiftUI
import UniformTypeIdentifiers

/// **Locate…** on a kept folder that is not connected (DESIGN §2, §3): it opens Locate Missing Originals for that one
/// folder (`MacRelink.ask(source:folder:)`, its sheet in Settings' own window). **While it is nil the button is not
/// drawn**, so no control that does nothing ships if that sheet is ever taken out.
@MainActor
enum MacLocateMissingOriginals {
    static var openFolder: ((_ source: MacSource.ID, _ folder: MacWatchedFolder) -> Void)? = { source, folder in
        MacRelink.shared.ask(source: source, folder: folder)
    }
}

struct MacSettingsSources: View {
    /// Closes Settings (for *Show in Library*).
    let close: () -> Void

    @Environment(AppServices.self) private var model
    @Environment(FrameCatalog.self) private var library
    @Environment(AppRouter.self) private var router
    @State private var picking = false
    @State private var refusal: String?
    @State private var reconnecting: LinkedFolder.ID?
    @State private var unlinking: LinkedFolder.ID?
    /// The folders each catalog or session not shown keeps in step, as its library said when the page asked.
    @State private var kept: [MacSource.ID: [MacWatchedFolder]] = [:]

    private var store: any MacLibraryData { MacLibraryUI.store(model) }

    var body: some View {
        VStack(alignment: .leading, spacing: MacMetric.pt(18)) {
            if !store.move.candidates.isEmpty { moveGroup }
            sources
            if !library.linkedFolders.isEmpty { linked }
            copiedIn
        }
        .task {
            MacRelink.shared.model = model
            await store.start()
            await readKept()
        }
        // A source opened, removed, read again or shown: its folders asked again.
        .onChange(of: store.sources.map { "\($0.id)\($0.status)\($0.imageCount ?? -1)" }) { _, _ in Task { await readKept() } }
        // A folder relinked (Locate Missing Originals): every catalog's folders asked again.
        .onChange(of: (store as? CatalogSourcesStore)?.relinks ?? 0) { _, _ in Task { await readKept() } }
        // Locate Missing Originals for one kept folder, in this window (DESIGN 2.5.0 §2, §3).
        .sheet(item: Binding(get: { MacRelink.shared.asking?.place == .settings ? MacRelink.shared.asking : nil },
                             set: { if $0 == nil, MacRelink.shared.asking?.place == .settings { MacRelink.shared.close() } })) { asking in
            MacLocateSheet(asking: asking).appEnvironment(model)
        }
        .alert(L("This folder cannot be located here"), isPresented: Binding(get: { MacRelink.shared.settingsRefusal != nil },
                                                                             set: { if !$0 { MacRelink.shared.settingsRefusal = nil } })) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(MacRelink.shared.settingsRefusal ?? "")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.openable) { result in
            guard case .success(let url) = result else { return }
            Task {
                do { _ = try await store.open(url) } catch { refusal = error.localizedDescription }
            }
        }
        .alert(L("This library cannot be shown"), isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
            Button(L("OK"), role: .cancel) {}
        } message: {
            Text(refusal.map { L(shown: $0) } ?? "")
        }
        .modifier(LinkedFolderActions(reconnecting: $reconnecting, unlinking: $unlinking))
    }

    /// What *Open Catalog or Folder…* may pick: the library sidebar's (`MacLibrarySidebar.openable`).
    static var openable: [UTType] {
        UTType.linkable + [UTType(filenameExtension: "spkcatalog", conformingTo: .package)].compactMap { $0 }
    }

    // MARK: the Mac library's sources

    private var sources: some View {
        let all = store.sources
        return MacSettingsGroup(title: L("Catalogs and folders"),
                                footer: L("SpektraLab never changes or deletes anything in your folders or in a Capture One catalog, and Remove from List deletes nothing on disk. Edits live in the app.")) {
            if all.isEmpty {
                MacSettingsRow(label: L("Reading the library…"), last: true)
            }
            ForEach(Array(all.enumerated()), id: \.element.id) { i, s in
                sourceRow(s, last: i == all.count - 1)
            }
            if let line = store.activity.working ?? store.activity.problem ?? store.activity.lastSync {
                MacSettingsCaption(L(shown: line))
                    .padding(.horizontal, MacMetric.pt(MacSettingsMetric.inset))
                    .padding(.bottom, MacMetric.pt(6))
            }
        } accessory: {
            HStack(spacing: MacMetric.pt(6)) {
                Button(L("New Catalog…")) { run { await MacCatalogActions.newCatalog(store) } }
                    .buttonStyle(MacSettingsButtonStyle())
                    .accessibilityIdentifier("mac.settings.sources.new")
                Button(L("Open Catalog or Folder…")) { picking = true }
                    .buttonStyle(MacSettingsButtonStyle())
                    .macSettingsItem("Link a Folder", "Reading the folder")
                    .accessibilityIdentifier("mac.settings.sources.open")
            }
        }
        .macSettingsItem("Library", "Sources", "Linked folders")
    }

    /// The old app library's frames, until they are moved into a catalog (`MacLibraryMove`).
    private var moveGroup: some View {
        MacSettingsGroup(title: L("SpektraLab Library"),
                         footer: L("Your library is a SpektraLab catalog now. The pictures are read where they are; nothing is moved or copied.")) {
            MacSettingsValueRow(label: L("\(store.move.candidates.count) pictures are not in a catalog yet"), value: "", last: true)
        } accessory: {
            Button(L("Move into a Catalog…")) {
                store.move.offer()
                close()
                router.toLibrary()
            }
            .buttonStyle(MacSettingsButtonStyle(kind: .primary))
            .accessibilityIdentifier("mac.settings.sources.move")
        }
    }

    /// A catalog command, its refusal shown.
    private func run(_ body: @escaping () async -> String?) {
        Task { if let why = await body() { refusal = why } }
    }

    /// The library sidebar's names (`MacLibrarySidebar.sourceName`): by what a source is, never by whose
    /// file it is.
    static func name(_ s: MacSource) -> String {
        switch s.kind {
        case .appLibrary: L("SpektraLab Library")
        case .captureOneCatalog, .catalog: L("Catalog: \(s.name)")
        case .captureOneSession, .session: L("Session: \(s.name)")
        case .folder: s.name
        }
    }

    /// "Connected", "Not connected" and why Open stands down, what failed; nothing before the source has been looked at.
    static func status(_ s: MacSource) -> (String, Bool)? {
        switch s.status {
        case .unknown: nil
        case .ready: (L("Connected"), false)
        case .offline: (L("Not connected: its disk or folder is not on this Mac now, so it cannot be opened."), true)
        case .busy: (L("Capture One is writing to it: read again in a moment"), false)
        case .inUse: (L("Open in another SpektraLab"), true)
        case .failed(let why): (L(shown: why), true)
        }
    }

    /// "1 image", "9,661 images": a count of one is never "1 images" (seen on a catalog's kept folder, 2026-11-25).
    static func images(_ n: Int) -> String { n == 1 ? L("1 image") : L("\(Fmt.thousands(n)) images") }

    /// "Capture One 16.8.6.25 Pro Mac · 9,661 images".
    private func facts(_ s: MacSource) -> String {
        var parts: [String] = []
        switch s.kind {
        case .captureOneCatalog, .captureOneSession: parts.append(["Capture One", s.format].compactMap { $0 }.joined(separator: " "))
        default: if let f = s.format { parts.append(f) }
        }
        if let n = s.imageCount { parts.append(Self.images(n)) }
        return parts.joined(separator: Fmt.dot)
    }

    private func sourceRow(_ s: MacSource, last: Bool) -> some View {
        let isShown = store.selectedSourceID == s.id
        return VStack(alignment: .leading, spacing: MacMetric.pt(3)) {
            HStack(alignment: .top, spacing: MacMetric.pt(8)) {
                Image(systemName: MacWords.symbol(s.kind)).font(MacMetric.font(14)).foregroundStyle(Theme.secondaryText)
                    .frame(width: MacMetric.pt(20), height: MacMetric.pt(18))
                VStack(alignment: .leading, spacing: MacMetric.pt(2)) {
                    HStack(alignment: .firstTextBaseline, spacing: MacMetric.pt(6)) {
                        Text(Self.name(s)).font(MacMetric.font(13, .semibold)).foregroundStyle(Theme.text)
                            .fixedSize(horizontal: false, vertical: true)
                        if isShown {
                            Text(L("In the Library")).font(MacMetric.font(10, .semibold)).foregroundStyle(Theme.onSelection)
                                .padding(.horizontal, MacMetric.pt(5)).frame(minHeight: MacMetric.pt(15))
                                .background(Theme.selection, in: Capsule())
                                .fixedSize()
                        }
                    }
                    let line = facts(s)
                    if !line.isEmpty {
                        Text(line).font(MacMetric.font(11)).monospacedDigit().foregroundStyle(Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let path = s.path {
                        Text((path as NSString).abbreviatingWithTildeInPath).font(MacMetric.font(11)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    if let c = s.copiedFrom { copiedLine(s, c) }
                    if let status = Self.status(s) {
                        Text(status.0).font(MacMetric.font(11, .medium)).foregroundStyle(status.1 ? Theme.danger : Theme.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // A catalog's or session's kept folders, whether the library shows it or not; a folder source's
                    // one is itself.
                    if s.acceptsFolders, let folders = isShown ? store.watchedFolders : kept[s.id], !folders.isEmpty {
                        watched(folders, of: s)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                actions(s)
            }
        }
        .padding(.horizontal, MacMetric.pt(MacSettingsMetric.inset))
        .padding(.vertical, MacMetric.pt(7))
        .overlay(alignment: .bottom) {
            if !last { MacSettingsHairline().padding(.leading, MacMetric.pt(MacSettingsMetric.inset + 28)) }
        }
        .contentShape(Rectangle())
        .contextMenu { menu(s) }
        .accessibilityIdentifier("mac.settings.source")
        .onAppear {
            #if DEBUG
            MacSettingsCheck.sawSource(s.id)
            #endif
        }
    }

    /// "Copied from ~/Pictures/Capture One Catalog.cocatalog · updated 24 Oct 2026 at 18:02", and *Update Now*.
    private func copiedLine(_ s: MacSource, _ c: MacCopiedFrom) -> some View {
        let from = c.path.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? L("Capture One")
        let when = c.lastTaken.map { $0.formatted(date: .abbreviated, time: .shortened) }
        return HStack(alignment: .firstTextBaseline, spacing: MacMetric.pt(6)) {
            Text(when.map { L("Copied from \(from) · updated \($0)") } ?? L("Copied from \(from)"))
                .font(MacMetric.font(11)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L("Update Now")) { run { await MacCatalogActions.update(store, s) } }
                .buttonStyle(MacSettingsButtonStyle())
                .disabled(store.activity.working != nil)
                .accessibilityIdentifier("mac.settings.sources.update")
        }
    }

    /// The folders a SpektraLab catalog or session keeps in step. One that is not connected is in the danger colour,
    /// with Locate…, which opens Locate Missing Originals for it (`MacLocateMissingOriginals`).
    private func watched(_ folders: [MacWatchedFolder], of s: MacSource) -> some View {
        VStack(alignment: .leading, spacing: MacMetric.pt(2)) {
            Text(L("Folders kept in step")).font(MacMetric.font(11, .semibold)).foregroundStyle(Theme.dim)
                .padding(.top, MacMetric.pt(3))
            ForEach(folders) { f in
                HStack(alignment: .firstTextBaseline, spacing: MacMetric.pt(6)) {
                    Image(systemName: f.isOnline ? "folder" : "exclamationmark.triangle").font(MacMetric.font(11))
                        .foregroundStyle(f.isOnline ? Theme.dim : Theme.danger)
                    Text((f.url.path as NSString).abbreviatingWithTildeInPath).font(MacMetric.font(11))
                        .foregroundStyle(f.isOnline ? Theme.secondaryText : Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    Spacer(minLength: MacMetric.pt(6))
                    Text(f.isOnline ? Self.images(f.imageCount) : L("Not connected"))
                        .font(MacMetric.font(11)).monospacedDigit().foregroundStyle(f.isOnline ? Theme.dim : Theme.danger)
                        .fixedSize()
                    if !f.isOnline, let locate = MacLocateMissingOriginals.openFolder {
                        Button(L("Locate…")) { locate(s.id, f) }
                            .buttonStyle(MacSettingsButtonStyle())
                            .accessibilityIdentifier("mac.settings.library.locate")
                            .onAppear {
                                #if DEBUG
                                MacSettingsCheck.sawLocate(f.id)
                                #endif
                            }
                    }
                }
                .accessibilityIdentifier("mac.settings.library.folder")
            }
        }
        .onAppear {
            #if DEBUG
            MacSettingsCheck.sawKeptFolders(s.id, folders.count)
            #endif
        }
    }

    /// Every catalog's and session's folders the library does not show, asked of each one's own library in turn.
    private func readKept() async {
        guard let store = store as? CatalogSourcesStore else { return }
        for s in store.sources where s.acceptsFolders && s.id != store.selectedSourceID {
            if let folders = await store.keptFolders(of: s.id) { kept[s.id] = folders } else { kept[s.id] = nil }
        }
    }

    /// A source not connected as a whole cannot be opened: its state line says why.
    private static func opens(_ s: MacSource) -> Bool {
        if case .offline = s.status { return false }
        return true
    }

    private func actions(_ s: MacSource) -> some View {
        HStack(spacing: MacMetric.pt(6)) {
            Button(L("Open")) { showInLibrary(s) }
                .buttonStyle(MacSettingsButtonStyle())
                .disabled(!Self.opens(s))
                .accessibilityIdentifier("mac.settings.library.open")
            Menu { menu(s) } label: {
                Image(systemName: "ellipsis.circle").font(MacMetric.font(15)).foregroundStyle(Theme.secondaryText)
                    .frame(width: MacMetric.pt(24), height: MacMetric.pt(22)).contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("Source Actions"))
            .accessibilityIdentifier("mac.settings.library.more")
        }
    }

    /// The row's menu, the `ellipsis.circle` and a secondary click alike (DESIGN §2's order): Open · Show in Finder ·
    /// Read Again · a Capture One catalog's Copy…, a copy's Update · Remove from List. The app's own library has no Remove.
    @ViewBuilder private func menu(_ s: MacSource) -> some View {
        Button { showInLibrary(s) } label: { Label(L("Open"), systemImage: "photo.on.rectangle") }
            .disabled(!Self.opens(s))
        if s.kind != .appLibrary {
            if let url = s.url {
                Button { showInFinder(url) } label: { Label(L("Show in Finder"), systemImage: "folder") }
            }
            Button { Task { await store.synchronize(s.id) } } label: { Label(L("Read Again"), systemImage: "arrow.clockwise") }
        }
        if s.kind == .captureOneCatalog {
            Button { run { await MacCatalogActions.copyToCatalog(store, s) } } label: {
                Label(L("Copy to SpektraLab Catalog…"), systemImage: "doc.on.doc")
            }
        }
        if s.isCopiedFromCaptureOne {
            Button { run { await MacCatalogActions.update(store, s) } } label: {
                Label(L("Update from Capture One"), systemImage: "arrow.triangle.2.circlepath")
            }
        }
        if s.kind != .appLibrary {
            Divider()
            Button(role: .destructive) { store.remove(source: s.id) } label: { Label(L("Remove from List"), systemImage: "minus.circle") }
        }
    }

    private func showInLibrary(_ s: MacSource) {
        Task {
            await store.select(source: s.id)
            router.toLibrary()
        }
    }

    /// A folder is opened in Finder; a package (a catalog) is shown in the folder that holds it.
    private func showInFinder(_ url: URL) {
        let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
            || ["cocatalog", "spkcatalog"].contains(url.pathExtension.lowercased())
        UIApplication.shared.open(isPackage ? url.deletingLastPathComponent() : url)
    }

    // MARK: folders linked the window's way

    private var linked: some View {
        MacSettingsGroup(title: L("Folders linked as frames"),
                         footer: L("Linked before the Mac library had sources of its own: every picture in them is a frame of the SpektraLab library. "
                                   + "New folders are opened above instead.")) {
            ForEach(Array(library.linkedFolders.enumerated()), id: \.element.id) { i, folder in
                linkedRow(folder, last: i == library.linkedFolders.count - 1)
            }
        }
        .task {
            await library.recheckFolders()
            await library.pollFolders()
        }
    }

    private func linkedRow(_ folder: LinkedFolder, last: Bool) -> some View {
        let menu = LinkedFolderMenu(folder: folder, reconnect: { reconnecting = folder.id }, unlink: { unlinking = folder.id })
        return VStack(alignment: .leading, spacing: MacMetric.pt(4)) {
            HStack(alignment: .top, spacing: MacMetric.pt(8)) {
                Image(systemName: folder.isConnected ? "folder" : "externaldrive.badge.xmark").font(MacMetric.font(14))
                    .foregroundStyle(folder.isConnected ? Theme.secondaryText : Theme.danger)
                    .frame(width: MacMetric.pt(20), height: MacMetric.pt(18))
                VStack(alignment: .leading, spacing: MacMetric.pt(2)) {
                    Text(folder.title).font(MacMetric.font(13, .semibold)).foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if folder.place != folder.title {
                        Text(folder.place).font(MacMetric.font(11)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(folder.statusLine).font(MacMetric.font(11, .medium)).foregroundStyle(folder.isConnected ? Theme.dim : Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                    if let hint = folder.statusHint { MacSettingsCaption(hint) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if folder.kind == .disk {
                    HStack(spacing: MacMetric.pt(4)) {
                        Text(L("Keep a local copy")).font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText).fixedSize()
                        MacSettingsCheckbox(label: L("Keep a local copy"), on: Binding(
                            get: { library.linkedFolders.first { $0.id == folder.id }?.keepsLocalCopy ?? false },
                            set: { library.setKeepsLocalCopy(folder.id, $0) }))
                    }
                    .macSettingsItem("Keep a local copy")
                }
                Menu { menu } label: {
                    Image(systemName: "ellipsis.circle").font(MacMetric.font(15)).foregroundStyle(Theme.secondaryText)
                        .frame(width: MacMetric.pt(24), height: MacMetric.pt(22)).contentShape(Rectangle())
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(L("Folder Actions"))
            }
        }
        .padding(.horizontal, MacMetric.pt(MacSettingsMetric.inset))
        .padding(.vertical, MacMetric.pt(7))
        .overlay(alignment: .bottom) {
            if !last { MacSettingsHairline().padding(.leading, MacMetric.pt(MacSettingsMetric.inset + 28)) }
        }
        .contextMenu { menu }
        .macSettingsItem("Linked folder actions")
    }

    // MARK: copied in

    private var copiedIn: some View {
        let n = library.storage.copiedInFrames + library.frames.filter { $0.source == .copiedIn }.count
        return MacSettingsGroup(title: L("Copied into SpektraLab")) {
            MacSettingsValueRow(label: n == 1 ? L("1 frame") : L("\(Fmt.thousands(n)) frames"), value: Fmt.gigabytes(library.storage.copiedInOriginals),
                                caption: L("The only copy of shares and files copied in. Never cleared."), last: true)
        }
        .macSettingsItem("Copied into SpektraLab", "%@ frames")
    }
}
