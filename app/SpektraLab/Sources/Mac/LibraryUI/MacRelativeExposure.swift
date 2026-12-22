import SwiftUI
import UIKit

/// Keep the order and variant identities of the original selection through frame creation.
@MainActor @Observable
final class MacRelativeExposure {
    static let shared = MacRelativeExposure()

    struct Request: Identifiable {
        let id = UUID()
        let images: [MacImage]
        let store: any MacLibraryData
    }

    struct Row: Identifiable, Equatable {
        let id: MacImage.ID
        let name: String
        let frame: LibraryFrame.ID?
        let plan: RelativeExposure?

        var changes: Bool {
            if case .change = plan { return true }
            return false
        }

        var detail: String {
            switch plan {
            case .change(let old, let new): "\(Fmt.signed(old, decimals: 2)) → \(Fmt.signed(new, decimals: 2)) EV"
            case .outOfRange: L("Outside −3 to +3 EV")
            case .exporting: L("Export in progress")
            case .disabled: L("Adjustments are off")
            case .unchanged: L("No change")
            case nil: L("Unavailable for this edit")
            }
        }
    }

    var asking: Request?
    private(set) var last: [Row] = []

    /// A folder or catalogue may still have frames in memory after leaving it.
    /// Keep its undo available when returning, without offering it in another source.
    func canUndo(in source: MacSource.ID?) -> Bool {
        !last.isEmpty && last.first?.id.source == source
    }

    private func busy(_ model: AppServices) -> Set<LibraryFrame.ID> {
        var ids = Set<LibraryFrame.ID>()
        if model.exporter.isExporting {
            for item in model.exporter.batch?.items ?? [] { ids.insert(item.id) }
        }
        let run = MacExportRun.shared
        if run.isRunning { ids.formUnion(run.lines.compactMap(\.frameID)) }
        return ids
    }

    private func adjustments(_ id: LibraryFrame.ID, _ model: AppServices) -> Adjustments? {
        guard let frame = model.library.frame(id), !frame.isComposite else { return nil }
        return (model.openSession(id)?.edit ?? frame.edit).adjustments
    }

    func preview(_ images: [MacImage], frames: [MacImage.ID: LibraryFrame.ID], offset: Double, model: AppServices) -> [Row] {
        let exporting = busy(model)
        let run = MacExportRun.shared
        var seen = Set<LibraryFrame.ID>()
        return images.map { image in
            let id = frames[image.id]
            let name = image.fileName + (image.variantCount > 1 ? " · \(image.variantNumber)/\(image.variantCount)" : "")
            let plan = id.flatMap { frame -> RelativeExposure? in
                guard seen.insert(frame).inserted, let a = adjustments(frame, model) else { return nil }
                return RelativeExposure(a, offset: offset, exporting: exporting.contains(frame)
                                        || (run.isRunning && run.pictureIDs.contains(image.id)))
            }
            return Row(id: image.id, name: name, frame: id, plan: plan)
        }
    }

    /// Validate the whole set synchronously before the first write. Undo restores only the
    /// exposure leaf, leaving any later changes to white balance, crop, etc. in place.
    @discardableResult
    func apply(_ rows: [Row], undo: Bool, model: AppServices) -> Bool {
        let exporting = busy(model)
        let run = MacExportRun.shared
        let changes = rows.filter(\.changes)
        guard !changes.isEmpty, let source = model.macLibrary.selectedSourceID,
              rows.allSatisfy({ $0.id.source == source }) else { return false }
        var values: [(LibraryFrame.ID, Double)] = []
        for row in changes {
            guard let id = row.frame, case let .change(old, new) = row.plan,
                  !exporting.contains(id), !(run.isRunning && run.pictureIDs.contains(row.id)),
                  let a = adjustments(id, model), a.enabled, a.exposure == (undo ? new : old)
            else { return false }
            values.append((id, undo ? old : new))
        }
        for (id, value) in values {
            model.change(id, as: .develop, HistoryLabel("Exposure", value: Fmt.signed(value, decimals: 2))) {
                $0.adjustments.exposure = value
            }
        }
        last = undo ? [] : changes
        MacLibraryActions.shared.developPreviews(of: values.map(\.0), model: model)
        return true
    }

    func undo(_ model: AppServices) {
        if !apply(last, undo: true, model: model) {
            MacLibraryActions.shared.refusalTitle = L("Undo Batch Exposure Offset")
            MacLibraryActions.shared.refusal = L("One or more photos changed or are being exported. No edits were made.")
        }
    }
}

/// Catalyst can leave a sheet on screen after the request clears. Like MacImportCover,
/// follow this sheet's own controller, never the key window or a different presentation.
private struct ExposureSheetHost: UIViewControllerRepresentable {
    final class Owner {
        weak var child: UIViewController?

        @MainActor func close() {
            var current = child
            while let page = current {
                if page.presentingViewController?.presentedViewController === page {
                    if !page.isBeingDismissed && page.presentedViewController == nil {
                        page.dismiss(animated: false)
                    }
                    return
                }
                current = page.parent
            }
        }
    }

    let owner: Owner
    func makeUIViewController(context: Context) -> UIViewController {
        let child = UIViewController()
        owner.child = child
        return child
    }
    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

struct MacRelativeExposureSheet: View {
    @State private var owner = ExposureSheetHost.Owner()
    let request: MacRelativeExposure.Request
    @Environment(AppServices.self) private var model
    @State private var frames: [MacImage.ID: LibraryFrame.ID] = [:]
    @State private var ready = false
    @State private var ticks = 0
    @State private var warning: String?
    private var batch: MacRelativeExposure { .shared }

    var body: some View {
        let rows = ready ? batch.preview(request.images, frames: frames, offset: Double(ticks) / 10, model: model) : []
        let count = rows.filter(\.changes).count
        let title = L("Apply to \(count)")
        VStack(alignment: .leading, spacing: MacMetric.pt(12)) {
            Text(L("Exposure Offset")).font(MacMetric.font(15, .semibold))
            Text(L("Adjust Edit exposure only. Film exposure stays unchanged.")).foregroundStyle(Theme.secondaryText)
            Stepper(value: $ticks, in: -30...30) {
                Text("\(Fmt.signed(Double(ticks) / 10)) EV").monospacedDigit()
            }
            .accessibilityIdentifier("offset.step")
            if ready {
                Text(L("Skipped: \(rows.count - count)")).foregroundStyle(Theme.secondaryText)
                ScrollView {
                    LazyVStack(spacing: MacMetric.pt(6)) {
                        ForEach(rows) { row in
                            HStack {
                                Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(row.detail).monospacedDigit().fixedSize()
                                    .foregroundStyle(row.changes ? Theme.text : Theme.secondaryText)
                            }
                        }
                    }
                }
                .frame(height: MacMetric.pt(CGFloat(min(rows.count, 8)) * 24))
            } else if warning == nil { ProgressView() }
            if let warning { Text(warning).foregroundStyle(Theme.danger) }
            HStack {
                Spacer()
                Button(L("Cancel")) { close() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button(title) { confirm(rows) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction).disabled(count == 0)
                    .accessibilityIdentifier("offset.apply")
            }
        }
        .font(MacMetric.font(13)).foregroundStyle(Theme.text)
        .padding(MacMetric.pt(20)).frame(width: MacMetric.pt(480)).background(Theme.sheet)
        .task { await prepare() }
        .background { ExposureSheetHost(owner: owner).frame(width: 0, height: 0) }
        .macPageActions(confirmTitle: title, confirmEnabled: count > 0, confirm: { confirm(rows) }, cancel: close)
    }

    private func close() {
        guard batch.asking?.id == request.id else { return }
        batch.asking = nil
        owner.close()
    }

    private func confirm(_ rows: [MacRelativeExposure.Row]) {
        // A second click or Return during dismissal must not apply the offset twice.
        guard batch.asking?.id == request.id else { return }
        if batch.apply(rows, undo: false, model: model) { close() }
        else { warning = L("One or more photos changed or are being exported. No edits were made.") }
    }

    private func prepare() async {
        let images = request.images.filter { !$0.isTrashed && !$0.isRemoved && !$0.isOffline && ($0.kind == .raw || $0.kind == .raster) }
        do {
            let limit = CatalogSourcesStore.carryLimit
            for start in stride(from: 0, to: images.count, by: limit) {
                try Task.checkCancellation()
                let ids = images[start..<min(start + limit, images.count)].map(\.id)
                let made = try await request.store.frames(for: ids, focus: nil)
                frames.merge(made.frames) { _, new in new }
            }
            ready = true
        } catch { warning = error.localizedDescription }
    }
}
