//  MacLocateSheet.swift — Locate Missing Originals' sheet and its menu item (design/2.5.0/DESIGN.md §3). The model is
//  `Mac/Library/MacRelink.swift`.
//
//  560 Mac points wide, as tall as its rows up to the window: the title, how many of the chosen pictures are missing and
//  from how many folders, one row per missing folder (its old path whole; how many chosen and how many in it; Choose
//  Folder… or Change…; what the chosen folder holds), the note that a folder is relinked whole, and Cancel and Relink N
//  Folders, which reads Done once every row that could be relinked has been. A row's check mark is `Theme.text`, never
//  the accent; a refusal is `Theme.danger`.

import SwiftUI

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

struct MacLocateSheet: View {
    let asking: MacRelink.Asking
    @Environment(AppServices.self) private var model
    @Environment(\.dismiss) private var dismiss
    private var relink: MacRelink { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("Locate Missing Originals")).font(MacMetric.font(15, .semibold)).foregroundStyle(Theme.text)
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
            }
            .frame(maxHeight: MacMetric.pt(380))
            .fixedSize(horizontal: false, vertical: relink.rows.count < 5)
            .background(RoundedRectangle(cornerRadius: MacMetric.pt(6)).stroke(Theme.rule, lineWidth: 1))
            .padding(.top, MacMetric.pt(12))
            Text(L("Relinking a folder relinks every picture in it, not only the chosen ones."))
                .font(MacMetric.font(12)).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, MacMetric.pt(10))
            HStack(spacing: MacMetric.pt(10)) {
                Spacer()
                Button(L("Cancel")) { close() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(relink.running)
                    .accessibilityIdentifier("relink.cancel")
                Button(primaryTitle) { primary() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!primaryEnabled)
                    .accessibilityIdentifier("relink.go")
            }
            .padding(.top, MacMetric.pt(14))
        }
        .padding(MacMetric.pt(20))
        .frame(width: MacMetric.pt(560))
        .background(Theme.sheet)
        .macPageActions(confirmTitle: primaryTitle, confirmEnabled: primaryEnabled, cancelEnabled: !relink.running,
                        confirm: primary, cancel: close)
        .accessibilityIdentifier("relink.sheet")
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
        dismiss()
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
