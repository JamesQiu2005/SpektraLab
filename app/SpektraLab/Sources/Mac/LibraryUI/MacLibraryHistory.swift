// One source visit owns one undo stack. Unlike a develop session, a Library
// action may span many variants or many images in a single SDK transaction.
import SwiftUI

struct LibraryAdjustment: Sendable {
    enum Kind: String, Sendable { case reject, clock }
    let source: MacSource.ID
    let revision: Int
    let kind: Kind
    let values: [(String, Int, Int)]
}

@MainActor @Observable
final class MacLibraryHistory {
    struct Step {
        let apply: @MainActor (_ reverse: Bool) async throws -> Void
    }
    private var undoable: [Step] = []
    private var redoable: [Step] = []
    private(set) var busy = false
    var hasHistory: Bool { !undoable.isEmpty || !redoable.isEmpty }
    func reset() {
        undoable.removeAll()
        redoable.removeAll()
    }
    func record(_ step: Step) {
        undoable.append(step)
        redoable.removeAll()
    }

    func move(back: Bool, store: CatalogSourcesStore) {
        guard !busy, let step = back ? undoable.last : redoable.last else { return }
        let revision = store.sourceRevision
        busy = true
        Task {
            defer { busy = false }
            do {
                guard revision == store.sourceRevision else { return }
                try await step.apply(back)
                guard revision == store.sourceRevision else { return }
                if back { redoable.append(step); undoable.removeLast() }
                else { undoable.append(step); redoable.removeLast() }
            } catch { MacLibraryActions.shared.refusal = error.localizedDescription }
        }
    }

    func perform(_ operation: @MainActor () async throws -> Step?) async throws {
        guard !busy else { throw BatchEditError.changed }
        busy = true
        defer { busy = false }
        if let step = try await operation() { record(step) }
    }

    func submit(_ change: LibraryAdjustment, store: CatalogSourcesStore, allowUpgrade: Bool) {
        guard !busy, !change.values.isEmpty else { return }
        busy = true
        Task { [store] in
            defer { busy = false }
            do {
                try await store.adjust(change, allowUpgrade: allowUpgrade)
                guard store.sourceRevision == change.revision else { return }
                record(Step { [weak store] reverse in
                    guard let store else { throw MacLibraryError.noSource }
                    try await store.adjust(change, reverse: reverse)
                })
            } catch {
                MacLibraryActions.shared.refusalTitle = L("Cannot Update Library")
                MacLibraryActions.shared.refusal = error.localizedDescription
            }
        }
    }
}

extension MacLibraryActions {
    func reject(_ rows: [MacImage], store: CatalogSourcesStore) {
        guard let source = store.selectedSource, source.managesRecords, store.supportsAdjustments,
              rows.allSatisfy({ $0.id.source == source.id && !$0.isTrashed && $0.variant != nil }) else { return }
        let on = !rows.allSatisfy(\.isRejected)
        let values: [(String, Int, Int)] = rows.compactMap { row in
            guard let variant = row.variant, row.isRejected != on else { return nil }
            return (variant, row.isRejected ? 1 : 0, on ? 1 : 0)
        }
        guard !values.isEmpty else { return }
        let change = LibraryAdjustment(source: source.id, revision: store.sourceRevision, kind: .reject, values: values)
        if store.needsLibraryUpgrade { upgradeChange = change }
        else { store.adjustmentHistory.submit(change, store: store, allowUpgrade: false) }
    }
}

struct ClockSelection: Identifiable {
    let id = UUID()
    let rows: [MacImage]
    let revision: Int

    // Compare floating camera wall times, including across midnight. No
    // daylight-saving rule on the Mac should change the measured interval.
    static func clock(_ value: String?) -> Date? {
        guard let value else { return nil }
        return ISO8601DateFormatter().date(from: value + "Z")
    }
}

struct CameraClockSheet: View {
    let selection: ClockSelection
    let store: CatalogSourcesStore
    @Environment(\.dismiss) private var dismiss
    @State private var reference = 0
    @State private var moving = 1
    @State private var wholeModel = false
    @State private var targets: [(String, Int)] = []
    @State private var prepared: [Int]?
    private var choice: [Int] { [reference, moving, wholeModel ? 1 : 0] }
    private var loading: Bool { prepared != choice }
    @State private var error: String?

    private var fixed: MacImage { selection.rows[reference] }
    private var shifted: MacImage { selection.rows[moving] }
    private var canExpand: Bool {
        shifted.cameraModel?.isEmpty == false && shifted.cameraModel != fixed.cameraModel
    }
    private var offset: Int? {
        guard let a = ClockSelection.clock(fixed.capturedLocal), let b = ClockSelection.clock(shifted.capturedLocal) else { return nil }
        return Int(a.timeIntervalSince(b).rounded())
    }
    private func anchor(_ title: String, index: Binding<Int>) -> some View {
        Picker(title, selection: index) {
            ForEach(selection.rows.indices, id: \.self) { n in
                let row = selection.rows[n]
                Text([row.fileName, row.cameraModel, row.capturedLocal].compactMap { $0 }.joined(separator: " · ")).tag(n)
            }
        }.pickerStyle(.menu)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Match Camera Clocks")).font(.headline)
            Text(L("Choose two photos taken at the same instant. The reference photo stays unchanged."))
            anchor(L("Reference"), index: $reference)
            anchor(L("Adjust"), index: $moving)
            if !canExpand || !wholeModel {
                Text(L("Adjust selected photos from the same camera model, except the reference."))
            }
            if canExpand {
                Toggle(L("Include all photos from this camera model in this library"), isOn: $wholeModel)
            }
            if loading { ProgressView().controlSize(.small) }
            else if let error { Text(error) }
            else if let offset {
                let delta = String(format: "%+lld", Int64(offset))
                Text(L("\(targets.count) photos · \(delta) seconds")).monospacedDigit()
            }
            Text(L("Only this library’s capture times change. Original files and EXIF stay untouched."))
            if store.needsLibraryUpgrade { Text(L("This also upgrades the library. Older versions cannot open it. Back it up first.")) }
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Apply")) { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(loading || error != nil || targets.isEmpty || offset == nil || offset == 0 ||
                              reference == moving || store.sourceRevision != selection.revision || store.adjustmentHistory.busy)
            }
        }
        .padding(24).frame(width: 560)
        .task(id: choice) { await prepare() }
    }

    private func prepare() async {
        let request = choice
        prepared = nil
        targets = []
        error = nil
        let adjusted = shifted, ref = fixed
        var values: [(String, Int)] = []
        do {
            if canExpand && wholeModel {
                guard let source = store.selectedSource, selection.revision == store.sourceRevision else { throw MacLibraryError.noSource }
                let h = try await store.handle(source)
                var query = LibraryQuery()
                query.cameraModels = [adjusted.cameraModel]
                query.full = true
                query.sort = .added
                var start = 0
                while !Task.isCancelled {
                    let page = try await store.client.images(h, query, offset: start, limit: 1000)
                    for row in page.images where row.capturedLocal != nil && row.uuid != ref.id.image && row.camera?.make == adjusted.cameraMake {
                        values.append((row.uuid, row.clockOffset ?? 0))
                    }
                    start += page.images.count
                    if page.images.isEmpty || start >= page.total { break }
                }
            } else {
                for row in selection.rows where row.id.image != ref.id.image && row.cameraModel == adjusted.cameraModel
                    && row.cameraMake == adjusted.cameraMake {
                    values.append((row.id.image, row.clockOffset))
                }
            }
            guard !Task.isCancelled else { return }
            targets = values
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        prepared = request
    }

    private func submit() {
        guard let offset, offset != 0, !loading, error == nil, reference != moving, store.sourceRevision == selection.revision else { return }
        let values = targets.map { ($0.0, $0.1, $0.1 + offset) }
        let change = LibraryAdjustment(source: fixed.id.source, revision: selection.revision, kind: .clock, values: values)
        store.adjustmentHistory.submit(change, store: store, allowUpgrade: store.needsLibraryUpgrade)
        dismiss()
    }
}
