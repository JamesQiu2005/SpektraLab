import SwiftUI

/// The photographer chooses the group, even for two identical bodies.
/// Never infer ownership from the model string, or touch the file's EXIF.
struct MacClockSheet: View {
    let store: CatalogSourcesStore
    let source: UUID
    @State private var photos: [MacImage]
    @State private var reference: String
    @State private var anchor: String
    @State private var last: CameraClock.Plan?
    @State private var busy = true
    @State private var problem = false
    let close: () -> Void

    init(store: CatalogSourcesStore, source: UUID, rows: [MacImage], close: @escaping () -> Void) {
        self.close = close
        self.store = store
        self.source = source
        var seen = Set<String>()
        let unique = rows.filter { seen.insert($0.id.image).inserted }
        _photos = State(initialValue: unique)
        _reference = State(initialValue: unique.first?.id.image ?? "")
        _anchor = State(initialValue: unique.dropFirst().first?.id.image ?? "")
    }

    private var plan: CameraClock.Plan? {
        func shot(_ row: MacImage) -> CameraClock.Shot {
            .init(id: row.id.image, time: row.capturedLocal ?? "")
        }
        guard photos.allSatisfy({ $0.id.source == source && !$0.isTrashed && !$0.isRemoved &&
            ($0.kind == .raw || $0.kind == .raster) }),
              let first = photos.first(where: { $0.id.image == reference }),
              let second = photos.first(where: { $0.id.image == anchor }) else { return nil }
        return try? CameraClock.plan(reference: shot(first), anchor: shot(second),
                                     targets: photos.filter { $0.id.image != reference }.map(shot))
    }

    private func choose(_ title: String, _ ref: Bool) -> some View {
        HStack {
            Text(title).foregroundStyle(Theme.secondaryText)
            Spacer()
            Picker(title, selection: Binding(get: { ref ? reference : anchor }, set: { id in
                if ref {
                    if anchor == id { anchor = reference }
                    reference = id
                } else {
                    if reference == id { reference = anchor }
                    anchor = id
                }
            })) {
                ForEach(photos) { row in
                    Text([row.fileName, row.cameraModel, row.capturedLocal].compactMap { $0 }.joined(separator: " · "))
                        .tag(row.id.image)
                }
            }
            .labelsHidden().pickerStyle(.menu)
            .accessibilityIdentifier(ref ? "clock.reference" : "clock.anchor")
        }
    }

    private func signed(_ seconds: Int) -> String {
        (seconds > 0 ? "+" : "") + String(seconds) + " s"
    }

    var body: some View {
        let preview = plan
        VStack(alignment: .leading, spacing: 14) {
            Label(L("Sync Camera Clocks…"), systemImage: "clock").font(.headline)
            Text(L("Select one reference photo and the photos to shift. Match two shots of the same instant."))
                .foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
            if photos.count > 1 {
                choose(L("Clock reference"), true)
                choose(L("Matching photo"), false)
            }
            Divider()
            if let preview {
                HStack {
                    Text(L("All selected photos except the reference")).fontWeight(.medium)
                    Spacer()
                    Text(signed(preview.seconds)).monospacedDigit().foregroundStyle(Theme.accent)
                        .accessibilityIdentifier("clock.offset")
                }
                let names = Dictionary(uniqueKeysWithValues: photos.map { ($0.id.image, $0.fileName) })
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(preview.changes, id: \.id) { change in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(names[change.id] ?? "").lineLimit(1).truncationMode(.middle)
                                Text(change.before + "  →  " + change.after)
                                    .monospacedDigit().foregroundStyle(Theme.secondaryText)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(L("Choose at least two dated photos with different clock readings."))
                    .foregroundStyle(Theme.dim)
                Spacer()
            }
            Text(L("Only library times change. Original files and EXIF stay untouched."))
                .foregroundStyle(Theme.secondaryText).fixedSize(horizontal: false, vertical: true)
            if problem {
                Text(L("Could not verify the library times. Check the selection and the last adjustment before retrying."))
                    .foregroundStyle(Theme.accent).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if let last {
                    Button { submit(last, undo: true) } label: {
                        Label(L("Restore Previous Capture Times") + " (" + signed(last.seconds) + ")", systemImage: "arrow.uturn.backward")
                    }.accessibilityIdentifier("clock.undo")
                }
                Spacer()
                Button(L("Cancel")) { close() }.keyboardShortcut(.cancelAction)
                Button(L("Adjust")) { if let preview { submit(preview, undo: false) } }
                    .buttonStyle(.borderedProminent).disabled(preview == nil)
                    .accessibilityIdentifier("clock.apply")
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.panel).foregroundStyle(Theme.text)
        .disabled(busy).interactiveDismissDisabled(busy)
        .task {
            do { last = try await store.lastClockChange(source) } catch { problem = true }
            busy = false
        }
    }

    private func submit(_ change: CameraClock.Plan, undo: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                try await store.adjustClock(change, in: source, undo: undo)
                busy = false
                close()
            } catch {
                last = try? await store.lastClockChange(source)
                problem = true
                busy = false
            }
        }
    }
}
