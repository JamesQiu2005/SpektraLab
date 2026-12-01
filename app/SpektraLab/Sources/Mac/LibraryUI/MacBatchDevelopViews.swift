//  MacBatchDevelopViews.swift — Develop with Defaults' sheet and its line in the info strip (DESIGN 2.5.0 §5).
//
//  The sheet, 460 Mac points wide: the scopes as radio rows with their sizes at the trailing edge, the film and paper a
//  new frame is made with (Settings › Develop's, "Last Used" resolved), the counts of the scope picked — counted off
//  the main actor, page by page, "Counting…" until they are known — and Cancel and Develop N. The strip's part: the
//  ring, "Developing 37 of 212" and Stop; when it ends, what it came to, and Review for the failures with Try Again.

import SwiftUI

/// The sheet (`MacLibraryDialogs` presents it while `MacBatchDevelop.shared.asking` is set).
struct MacBatchDevelopSheet: View {
    let asking: MacBatchDevelop.Asking
    @Environment(AppServices.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var picked = 0
    @State private var counts: MacBatchDevelop.Counts?
    @State private var refusal: String?
    private var batch: MacBatchDevelop { .shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("Develop with Defaults")).font(MacMetric.font(15, .semibold)).foregroundStyle(Theme.text)
                .padding(.bottom, MacMetric.pt(12))
            ForEach(Array(asking.scopes.enumerated()), id: \.element.id) { i, scope in
                Button { picked = i } label: {
                    HStack(spacing: MacMetric.pt(8)) {
                        Image(systemName: picked == i ? "largecircle.fill.circle" : "circle")
                            .font(MacMetric.font(13)).foregroundStyle(picked == i ? Theme.accent : Theme.secondaryText)
                        Text(scope.title).font(MacMetric.font(13)).foregroundStyle(Theme.text)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: MacMetric.pt(8))
                        if let n = store.map({ MacBatchDevelop.size(scope, store: $0) }) ?? nil {
                            Text(Fmt.thousands(n)).font(MacMetric.font(13)).monospacedDigit().foregroundStyle(Theme.secondaryText)
                        }
                    }
                    .frame(minHeight: MacMetric.pt(24))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(picked == i ? .isSelected : [])
                .accessibilityIdentifier("batch.scope.\(scope.id)")
            }
            HStack(alignment: .firstTextBaseline) {
                Text(MacBatchDevelop.defaultsText(asking.defaults)).font(MacMetric.font(13)).foregroundStyle(Theme.text)
                Spacer(minLength: MacMetric.pt(8))
                TextButton(title: L("Settings › Develop"), color: Theme.accent, font: MacMetric.font(12, .medium)) {
                    batch.asking = nil
                    dismiss()
                    model.router.dismissAllSheets()
                    SettingsRequest.next = .newFrames
                    model.router.show(.settings)
                }
                .fixedSize()
                .accessibilityIdentifier("batch.settings")
            }
            .padding(.top, MacMetric.pt(14))
            countLines.padding(.top, MacMetric.pt(10))
            if let refusal {
                Text(refusal).font(MacMetric.font(12)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true).padding(.top, MacMetric.pt(8))
            }
            HStack(spacing: MacMetric.pt(10)) {
                Spacer()
                Button(L("Cancel")) { close() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("batch.cancel")
                Button(primaryTitle) { begin() }
                    .keyboardShortcut(.defaultAction)
                    .disabled((counts?.develop ?? 0) == 0)
                    .accessibilityIdentifier("batch.develop")
            }
            .padding(.top, MacMetric.pt(16))
        }
        .padding(MacMetric.pt(20))
        .frame(width: MacMetric.pt(460))
        .background(Theme.sheet)
        .task(id: picked) { await count() }
        .macPageActions(confirmTitle: primaryTitle, confirmEnabled: (counts?.develop ?? 0) > 0, confirm: begin, cancel: close)
    }

    private var store: (any MacLibraryData)? { batch.store }

    private var primaryTitle: String {
        guard let n = counts?.develop, n > 0 else { return L("Develop") }
        return L("Develop \(Fmt.thousands(n))")
    }

    /// The four counts of the scope picked, zeros left out; "Counting…" until they are known.
    @ViewBuilder private var countLines: some View {
        VStack(alignment: .leading, spacing: MacMetric.pt(3)) {
            if let c = counts {
                if c.develop == 0 {
                    Text(L("Nothing to develop here.")).font(MacMetric.font(13)).foregroundStyle(Theme.secondaryText)
                } else {
                    line(c.develop, L("\(Fmt.thousands(c.develop)) will be developed"), strong: true)
                }
                // One picture is "it", never "1 … they are" (seen in the sheet's capture, 2026-11-25).
                line(c.edited, c.edited == 1 ? L("1 already edited: left as it is")
                                             : L("\(Fmt.thousands(c.edited)) already edited: left as they are"))
                line(c.alreadyDeveloped, c.alreadyDeveloped == 1 ? L("1 already developed: left as it is")
                                                         : L("\(Fmt.thousands(c.alreadyDeveloped)) already developed: left as they are"))
                line(c.notConnected, L("\(Fmt.thousands(c.notConnected)) not connected: skipped"))
                line(c.unreadable, L("\(Fmt.thousands(c.unreadable)) cannot be read: skipped"))
                line(c.composite, c.composite == 1 ? L("1 pair or double exposure: skipped")
                                                   : L("\(Fmt.thousands(c.composite)) pairs or double exposures: skipped"))
            } else {
                Text(L("Counting…")).font(MacMetric.font(13)).foregroundStyle(Theme.secondaryText)
                    .accessibilityIdentifier("batch.counting")
            }
        }
        .frame(minHeight: MacMetric.pt(60), alignment: .top)
    }

    @ViewBuilder private func line(_ n: Int, _ text: String, strong: Bool = false) -> some View {
        if n > 0 {
            Text(text).font(MacMetric.font(13, strong ? .semibold : .regular)).monospacedDigit()
                .foregroundStyle(strong ? Theme.text : Theme.secondaryText)
        }
    }

    private func count() async {
        counts = nil
        refusal = MacBatchDevelop.refusal(model: model)
        guard let store, asking.scopes.indices.contains(picked) else { return }
        do {
            let c = try await MacBatchDevelop.count(asking.scopes[picked], store: store, model: model, defaults: asking.defaults)
            guard !Task.isCancelled else { return }
            counts = c
            #if DEBUG
            MacBatchDevelop.shared.sheetCounts = c
            #endif
        } catch {
            if !Task.isCancelled { refusal = L("The library could not be read: \(error.localizedDescription)") }
        }
    }

    private func begin() {
        guard let store, let c = counts, c.develop > 0 else { return }
        if let why = batch.start(asking.scopes[picked], expected: c.develop, defaults: asking.defaults, store: store, model: model) {
            refusal = why
            return
        }
        dismiss()
    }

    private func close() {
        batch.asking = nil
        dismiss()
    }
}

/// The batch's part of the info strip, at its trailing end: running, the ring, its line and Stop; ended, what it came
/// to and, with failures, Review. A click on the ended line dismisses it.
struct MacBatchDevelopStatus: View {
    /// "37 of 212" rather than "Developing 37 of 212", in a narrow strip (`MacInfoStrip`).
    var compact = false
    private var batch: MacBatchDevelop { .shared }
    @State private var reviewing = false
    static let size: CGFloat = 10

    var body: some View {
        HStack(spacing: MacMetric.pt(5)) {
            if batch.isRunning {
                ProgressRing(progress: batch.fraction, diameter: MacMetric.pt(10), lineWidth: 1.5, track: Theme.rule)
                Text(compact ? batch.shortLine : batch.line).font(MacMetric.font(Self.size)).monospacedDigit()
                    .foregroundStyle(Theme.secondaryText).fixedSize()
                    .accessibilityLabel(batch.line)
                TextButton(title: L("Stop"), color: Theme.accent, font: MacMetric.font(Self.size, .medium)) { batch.stop() }
                    .fixedSize().frame(height: MacInfoStrip.height)
                    .accessibilityIdentifier("batch.stop")
            } else {
                Text(batch.line).font(MacMetric.font(Self.size)).monospacedDigit()
                    .foregroundStyle(batch.failures.isEmpty ? Theme.secondaryText : Theme.text).fixedSize()
                    .onTapGesture { batch.dismissed = true }
                    // VoiceOver's way to the same dismissal: a tap gesture alone offers none (the review, 2026-11-25).
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(named: L("Dismiss")) { batch.dismissed = true }
                    .accessibilityIdentifier("batch.ended")
                if !batch.failures.isEmpty {
                    TextButton(title: L("Review"), color: Theme.accent, font: MacMetric.font(Self.size, .medium)) { reviewing = true }
                        .fixedSize().frame(height: MacInfoStrip.height)
                        .accessibilityIdentifier("batch.review")
                        .popover(isPresented: $reviewing) { review }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("batch.status")
    }

    /// Each failed picture's name and why, and Try Again for those alone.
    private var review: some View {
        VStack(alignment: .leading, spacing: MacMetric.pt(6)) {
            ScrollView {
                VStack(alignment: .leading, spacing: MacMetric.pt(4)) {
                    ForEach(batch.failures) { f in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.row.fileName).font(MacMetric.font(12, .medium)).foregroundStyle(Theme.text)
                            Text(f.reason).font(MacMetric.font(11)).foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .frame(maxHeight: MacMetric.pt(240))
            HStack {
                Spacer()
                Button(L("Try Again")) { reviewing = false; batch.tryAgain() }
                    .accessibilityIdentifier("batch.retry")
            }
        }
        .padding(MacMetric.pt(12))
        .frame(width: MacMetric.pt(300))
    }

    /// The part's width as the strip draws it (`MacInfoStrip.Fit` reserves it first: it is the one way to Stop).
    @MainActor static func width(compact: Bool = false) -> CGFloat {
        let b = MacBatchDevelop.shared
        guard b.showsInStrip else { return 0 }
        let size = Self.size / MacMetric.scale
        func w(_ s: String, _ weight: UIFont.Weight = .regular) -> CGFloat {
            ceil((s as NSString).size(withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)]).width)
        }
        let gap = MacMetric.pt(5)
        if b.isRunning { return MacMetric.pt(10) + gap + w(compact ? b.shortLine : b.line) + gap + w(L("Stop"), .medium) }
        return w(b.line) + (b.failures.isEmpty ? 0 : gap + w(L("Review"), .medium))
    }
}
