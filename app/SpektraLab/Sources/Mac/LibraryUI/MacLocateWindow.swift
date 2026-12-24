//  MacLocateWindow.swift — Locate Missing Originals' window and its menu item (design/2.5.0/DESIGN.md §3). The model is
//  `Mac/Library/MacRelink.swift`.
//
//  **A window of its own** (the owner, 2026-12-24; a sheet until then, whose AppKit window kept a form sheet's height with
//  the page in the middle of it, and which held the folder panel back: `MacOpenPanel.present`). It is the app's second
//  scene (`SpektraLabApp`), opened by `RootView` when `MacRelink.asking` is set and gone when it is nil; its red button is
//  Cancel. Its size is its page's, whatever the page's is: no resizing, no full screen, so the green button is grey.
//  Every other window of the app is the main one: `MacWindow.main`, never "the first scene".
//
//  560 Mac points wide, as tall as its rows, which scroll past 380 or the display's height: the title on the traffic
//  lights' line, how many of the chosen pictures are missing and
//  from how many folders, one row per missing folder (its old path whole; how many chosen and how many in it; Choose
//  Folder… or Change…; what the chosen folder holds), the note that a folder is relinked whole, and Cancel and Relink N
//  Folders, which reads Done once every row that could be relinked has been. A row's check mark is `Theme.text`, never
//  the accent; a refusal is `Theme.danger`.

import SwiftUI
import UIKit

/// The grid's and the develop browser's secondary-click item: present only when the chosen pictures include a missing
/// one, directly under Info (or where Info stands, for a picture never opened).
struct MacLocateItem: View {
    let chosen: [MacImage]
    @Environment(AppServices.self) private var model

    static func offers(_ chosen: [MacImage]) -> Bool { chosen.contains { $0.isOffline && $0.kind != .pair } }

    var body: some View {
        if Self.offers(chosen) {
            Button {
                MacRelink.shared.ask(chosen: chosen, store: MacLibraryUI.store(model), model: model)
            } label: { Label(L("Locate Missing Originals…"), systemImage: "folder.badge.questionmark") }
            .accessibilityIdentifier("library.menu.locate")
        }
    }
}

/// The scene itself: which it is, its size, and its end.
@MainActor
enum MacLocateWindow {
    /// The scene's id, for `openWindow`.
    static let id = "locate-missing-originals"
    /// The band the traffic lights stand in, in the scene's points: the page's title is on its line.
    static let band: CGFloat = 41

    private(set) static weak var scene: UIWindowScene?
    static var window: UIWindow? { scene?.windows.first { $0.rootViewController != nil } }
    private static var ended: NSObjectProtocol?
    private static var size = CGSize.zero
    private static var placed = false

    /// The page has come to a window. One that nothing was asked for (restored at launch, or its question closed before it
    /// was up) goes at once, and so does a second.
    static func adopt(_ window: UIWindow) {
        guard let s = window.windowScene, s !== scene else { return }
        guard scene == nil, MacRelink.shared.asking != nil else { destroy(s); return }
        scene = s
        placed = false
        s.title = L("Locate Missing Originals")          // the Window menu's; the page draws its own
        s.titlebar?.titleVisibility = .hidden
        s.sizeRestrictions?.allowsFullScreen = false
        // The main window's plain keys are not this one's, nor its Return and Escape the main window's.
        MacShortcutRegistry.shared.inFront = { ($0?.windowScene === scene && scene != nil) == isKey }
        // The red button.
        ended = NotificationCenter.default.addObserver(forName: UIScene.didDisconnectNotification, object: s, queue: .main) { _ in
            MainActor.assumeIsolated { forget(); MacRelink.shared.close() }
        }
        fit(size)
    }

    /// The window as large as its page, over the middle of the main window when it opens.
    static func fit(_ page: CGSize) {
        size = page
        guard let scene, page.width > 1, page.height > 1 else { return }
        scene.sizeRestrictions?.minimumSize = page
        scene.sizeRestrictions?.maximumSize = page
        guard !placed, let over = MacWindow.main?.effectiveGeometry.systemFrame, over.width > 0 else { return }
        placed = true
        let w = page.width * MacMetric.scale, h = page.height * MacMetric.scale
        scene.requestGeometryUpdate(.Mac(systemFrame: CGRect(x: (over.midX - w / 2).rounded(), y: (over.midY - h / 2).rounded(), width: w, height: h)))
    }

    /// Asked for again while it is open: to the front.
    static func front() {
        guard let scene else { return }
        UIApplication.shared.requestSceneSessionActivation(scene.session, userActivity: nil, options: nil)
    }

    static func close() {
        guard let s = scene else { return }
        forget()
        destroy(s)
    }

    /// Whether the keys are this window's.
    private static var isKey: Bool {
        guard let window, let ns = MacDisplay.nsWindow(for: window) else { return false }
        return (ns.value(forKey: "isKeyWindow") as? Bool) == true
    }

    private static func forget() {
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = nil
        scene = nil
        MacShortcutRegistry.shared.inFront = nil
    }

    private static func destroy(_ s: UIWindowScene) {
        UIApplication.shared.requestSceneSessionDestruction(s.session, options: nil)
    }
}

/// `RootView`'s: the window opened when something is asked, from the library or from Settings.
struct MacLocateWindowOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onChange(of: MacRelink.shared.asking?.id) { _, now in
            if now != nil, MacLocateWindow.scene == nil { openWindow(id: MacLocateWindow.id) }
        }
    }
}

/// The scene's root: the page at the interface scale, and the window kept to its size.
struct MacLocateWindowRoot: View {
    @AppStorage(InterfaceScale.key) private var raw = InterfaceScale.standard.rawValue
    @Environment(\.displayScale) private var displayScale
    @State private var page = CGSize.zero

    var body: some View {
        let f = (InterfaceScale(rawValue: raw) ?? .standard).factor(.macPoints)
        ZStack(alignment: .topLeading) {
            if let asking = MacRelink.shared.asking { MacLocatePage(asking: asking) }
        }
        .environment(\.interfaceFactor, f)
        .environment(\.displayScale, displayScale * f)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { page = $0 }
        .scaleEffect(f, anchor: .topLeading)
        .frame(width: page.width * f, height: page.height * f, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.background)
        .background(Probe())
        .ignoresSafeArea()
        .appColorScheme()
        .tint(Theme.accent)
        .onChange(of: CGSize(width: (page.width * f).rounded(.up), height: (page.height * f).rounded(.up)), initial: true) { _, now in MacLocateWindow.fit(now) }
        .onChange(of: MacRelink.shared.asking == nil) { _, none in if none { MacLocateWindow.close() } }
        // While folders are being relinked the window stays, as its Cancel does.
        .onChange(of: MacRelink.shared.running) { _, now in MacLocateWindow.scene?.windowingBehaviors?.isClosable = !now }
    }

    private struct Probe: UIViewRepresentable {
        final class V: UIView {
            override func didMoveToWindow() { super.didMoveToWindow(); if let window { MacLocateWindow.adopt(window) } }
        }
        func makeUIView(context: Context) -> V { let v = V(); v.isUserInteractionEnabled = false; return v }
        func updateUIView(_ view: V, context: Context) {}
    }
}

struct MacLocatePage: View {
    let asking: MacRelink.Asking
    @Environment(\.interfaceFactor) private var factor
    /// The rows' own height.
    @State private var rowsHeight: CGFloat = 0
    private var relink: MacRelink { .shared }

    /// The list's height: its rows', up to 380 Mac points and what the display has beside the rest of the page.
    private var listHeight: CGFloat {
        let screen = (MacLocateWindow.scene?.screen.bounds.height ?? 1000) * 0.9 / factor
        return min(rowsHeight, MacMetric.pt(380), max(screen - MacMetric.pt(230), MacMetric.pt(80)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("Locate Missing Originals")).font(MacMetric.font(13, .semibold)).foregroundStyle(Theme.text)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity)
                .frame(height: MacLocateWindow.band / factor)
                .padding(.bottom, MacMetric.pt(8))
            Text(header).font(MacMetric.font(13)).monospacedDigit().foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("Choose where each folder is now. Edits, ratings and albums stay with their pictures."))
                .font(MacMetric.font(13)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, MacMetric.pt(2))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(relink.rows.enumerated()), id: \.element.id) { i, row in
                        rowView(row)
                        if i < relink.rows.count - 1 { Rectangle().fill(Theme.rule).frame(height: 1) }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { rowsHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: listHeight)
            .overlay(RoundedRectangle(cornerRadius: MacMetric.pt(6), style: .continuous).strokeBorder(Theme.rule, lineWidth: 1))
            .padding(.top, MacMetric.pt(12))
            Text(L("Relinking a folder relinks every picture in it, not only the chosen ones."))
                .font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, MacMetric.pt(10))
            HStack(spacing: MacMetric.pt(8)) {
                Spacer()
                pill(L("Cancel"), enabled: !relink.running, action: close)
                    .accessibilityIdentifier("relink.cancel")
                pill(primaryTitle, main: true, enabled: primaryEnabled, action: primary)
                    .accessibilityIdentifier("relink.go")
            }
            .padding(.top, MacMetric.pt(14))
        }
        .padding(.horizontal, MacMetric.pt(20))
        .padding(.bottom, MacMetric.pt(18))
        .frame(width: MacMetric.pt(560))
        .macPageActions(confirmTitle: primaryTitle, confirmEnabled: primaryEnabled, cancelEnabled: !relink.running,
                        confirm: primary, cancel: close)
        .accessibilityIdentifier("relink.sheet")
    }

    /// `CapsuleButton`'s look, as wide as its words in each language and a margin either side (as History's Go to This Step).
    private func pill(_ title: String, main: Bool = false, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(MacMetric.font(13, .semibold)).foregroundStyle(main ? Theme.onSelection : Theme.text)
                .lineLimit(1)
                .padding(.horizontal, MacMetric.pt(16))
                .frame(minWidth: MacMetric.pt(76))
                .frame(height: MacMetric.pt(28))
                .background(Capsule().fill(main ? Theme.accent : Theme.card))
                .contentShape(Capsule())
        }
        .buttonStyle(PressStyle(scale: 0.98))
        .rowEnabled(enabled)
        .disabled(!enabled)
    }

    /// "12 of the 30 chosen pictures are missing, from 2 folders." From Settings, the folder's catalog.
    private var header: String {
        let folders = relink.rows.count
        guard let chosen = asking.chosen else { return L("A folder of “\(asking.sourceName)” is not connected.") }
        let n = Fmt.thousands(asking.missing), of = Fmt.thousands(chosen)
        if folders == 1 { return L("\(n) of the \(of) chosen pictures are missing, from 1 folder.") }
        return L("\(n) of the \(of) chosen pictures are missing, from \(Fmt.thousands(folders)) folders.")
    }

    private var primaryTitle: String {
        if relink.isDone { return L("Done") }
        let n = relink.relinkable
        return n == 1 || n == 0 ? L("Relink 1 Folder") : L("Relink \(Fmt.thousands(n)) Folders")
    }
    private var primaryEnabled: Bool { !relink.running && (relink.relinkable > 0 || relink.isDone) }

    private func primary() {
        if relink.isDone { close(); return }
        Task { await relink.relinkAll() }
    }

    private func close() {
        guard !relink.running else { return }
        relink.close()
    }

    // MARK: a row

    private func rowView(_ row: MacRelink.Row) -> some View {
        HStack(alignment: .top, spacing: MacMetric.pt(8)) {
            Image(systemName: icon(row)).font(MacMetric.font(12))
                .foregroundStyle(iconColour(row))
                .frame(width: MacMetric.pt(16), height: MacMetric.pt(17))
            VStack(alignment: .leading, spacing: MacMetric.pt(2)) {
                Text((row.location.dir as NSString).abbreviatingWithTildeInPath).font(MacMetric.font(13, .medium))
                    .foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(counts(row)).font(MacMetric.font(11)).monospacedDigit().foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
                stateLine(row)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if row.blocked == nil { button(row) }
        }
        .padding(.horizontal, MacMetric.pt(10))
        .padding(.vertical, MacMetric.pt(8))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("relink.row")
    }

    private func icon(_ row: MacRelink.Row) -> String {
        switch row.state {
        case .found, .relinked: "checkmark"
        case .relinking, .looking: "magnifyingglass"
        default: "exclamationmark.triangle"
        }
    }
    private func iconColour(_ row: MacRelink.Row) -> Color {
        switch row.state {
        case .found, .relinked, .relinking, .looking: Theme.text
        default: Theme.danger
        }
    }

    /// "9 chosen · 240 pictures in this folder".
    private func counts(_ row: MacRelink.Row) -> String {
        let here = row.pictures == 1 ? L("1 picture in this folder") : L("\(Fmt.thousands(row.pictures)) pictures in this folder")
        guard let c = row.chosen else { return here }
        return L("\(Fmt.thousands(c)) chosen") + Fmt.dot + here
    }

    @ViewBuilder private func stateLine(_ row: MacRelink.Row) -> some View {
        if let blocked = row.blocked {
            line(blocked, Theme.danger)
        } else {
            switch row.state {
            case .notLocated: line(L("Not located"), Theme.secondaryText)
            case .looking: line(L("Looking in the chosen folder…"), Theme.secondaryText)
            case .found(let url, let f): line(place(url) + Fmt.dot + found(f), Theme.secondaryText)
            case .refused(let url, let why):
                if let url { line(place(url), Theme.secondaryText) }
                line(why, Theme.danger)
                line(L("Not located"), Theme.secondaryText)
            case .relinking(let url): line(place(url) + Fmt.dot + L("Relinking…"), Theme.secondaryText)
            case .relinked(let url, _): line(place(url) + Fmt.dot + L("Relinked"), Theme.text)
            case .failed(let url, let why):
                line(place(url), Theme.secondaryText)
                line(why, Theme.danger)
            }
        }
    }

    private func line(_ s: String, _ colour: Color) -> some View {
        Text(s).font(MacMetric.font(11, .medium)).monospacedDigit().foregroundStyle(colour)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func place(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

    /// "18 of 18 found", or "16 of 18 found. 2 will stay missing."
    private func found(_ f: MacRelinkPlan.Finding) -> String {
        let a = Fmt.thousands(f.found), b = Fmt.thousands(f.total)
        return f.missing == 0 ? L("\(a) of \(b) found") : L("\(a) of \(b) found. \(Fmt.thousands(f.missing)) will stay missing.")
    }

    @ViewBuilder private func button(_ row: MacRelink.Row) -> some View {
        switch row.state {
        case .relinked, .relinking:
            EmptyView()
        default:
            let first: Bool = { if case .notLocated = row.state { true } else { false } }()
            Button(first ? L("Choose Folder…") : L("Change…")) { relink.choose(row.id) }
                .buttonStyle(MacSettingsButtonStyle())
                .disabled(relink.running)
                .fixedSize()
                .accessibilityIdentifier("relink.choose")
        }
    }
}
