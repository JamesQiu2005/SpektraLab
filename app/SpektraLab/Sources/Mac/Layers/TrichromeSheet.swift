import SwiftUI
import CoreImage

struct TrichromeSelection: Identifiable {
    let id = UUID()
    let photos: [LibraryFrame]
}

struct TrichromeSheet: View {
    typealias Channel = Trichrome.Channel
    let selection: TrichromeSelection
    let cancel: () -> Void
    let create: (Trichrome) -> Void
    @State private var project: Trichrome
    @State private var preview: CGImage?
    @State private var failed = false

    init(selection: TrichromeSelection, cancel: @escaping () -> Void, create: @escaping (Trichrome) -> Void) {
        self.selection = selection
        self.cancel = cancel
        self.create = create
        let ids = selection.photos.map(\.id)
        _project = State(initialValue: Trichrome(red: ids[0], green: ids[1], blue: ids[2]))
    }

    private var ordered: [LibraryFrame] {
        project.captures.compactMap { shot in selection.photos.first { $0.id == shot.frame } }
    }

    var body: some View {
        let photos = ordered
        let layout = project.layout(for: photos)
        VStack(spacing: 14) {
            HStack {
                Text(L("Trichrome")).font(Theme.Font.ui(20, .semibold))
                Spacer()
                if let size = layout?.size {
                    Text(PixelSize(width: Int(size.width), height: Int(size.height)).text)
                        .monospacedDigit().foregroundStyle(Theme.secondaryText)
                }
            }
            ZStack {
                Color.black
                if layout == nil { Text(L("The photographs no longer overlap.")).foregroundStyle(.white) }
                else if failed { Text(L("Preview unavailable")).foregroundStyle(.white) }
                else if let preview { Image(decorative: preview, scale: 1).resizable().scaledToFit() }
                else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(spacing: 10) {
                ForEach(Channel.allCases, id: \.self) { c in
                    HStack(spacing: 10) {
                        Text(String(c.rawValue.prefix(1)).uppercased())
                            .font(Theme.Font.ui(13, .bold)).foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(c == .red ? Color.red : c == .green ? Color.green : Color.blue, in: Circle())
                        Menu {
                            ForEach(Channel.allCases, id: \.self) { other in
                                if let photo = selection.photos.first(where: { $0.id == project[other].frame }) {
                                    Button { project.exchange(c, other) } label: {
                                        if c == other { Label(photo.fileName, systemImage: "checkmark") }
                                        else { Text(photo.fileName) }
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Text(selection.photos.first(where: { $0.id == project[c].frame })?.fileName ?? "")
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                            }.contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("trichrome.source." + c.rawValue)
                        offset(c, "X", \.x, limit: selection.photos[0].developSize.width - 1)
                        offset(c, "Y", \.y, limit: selection.photos[0].developSize.height - 1)
                    }
                }
            }
            .padding(14).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 20) {
                Button(L("Cancel"), action: cancel).keyboardShortcut(.cancelAction)
                Button(L("Reset alignment")) {
                    for c in Channel.allCases { project[c].x = 0; project[c].y = 0 }
                }
                Spacer()
                Button { create(project) } label: {
                    Text(L("Create")).font(Theme.Font.ui(14, .semibold))
                        .foregroundStyle(Theme.onSelection)
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .background(Theme.accent, in: Capsule())
                }
                    .keyboardShortcut(.defaultAction).buttonStyle(.plain)
                    .disabled(layout == nil || failed || preview == nil)
                    .accessibilityIdentifier("trichrome.create")
            }
        }
        .padding(22).foregroundStyle(Theme.text)
        .task(id: project) {
            guard let layout else { return }
            let current = project
            failed = false
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let made = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                let size = PixelSize(width: Int(layout.size.width), height: Int(layout.size.height)).scaled(toLongEdge: 1200)
                guard let image = current.preview(photos, layout: layout, size: size) else { return nil }
                return DoubleGuide.context().createCGImage(image, from: image.extent)
            }.value
            guard !Task.isCancelled else { return }
            preview = made
            failed = made == nil
        }
    }

    private func offset(_ c: Channel, _ axis: String, _ key: WritableKeyPath<Trichrome.Capture, Int>, limit: Int) -> some View {
        // Apply each press to the current capture, even when multiple events
        // arrive before SwiftUI has redrawn the displayed value.
        func move(_ delta: Int) {
            let next = project[c][keyPath: key] + delta
            if (-limit...limit).contains(next) { project[c][keyPath: key] = next }
        }
        let value = project[c][keyPath: key]
        func button(_ delta: Int) -> some View {
            let id = "trichrome." + c.rawValue + "." + axis
            let label = String(c.rawValue.prefix(1)).uppercased() + " " + axis
            return Button { move(delta) } label: {
                Image(systemName: delta < 0 ? "minus" : "plus")
                    .font(Theme.Font.ui(12, .semibold))
                    .frame(width: 34, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).buttonRepeatBehavior(.enabled)
            .disabled(value == limit * delta)
            .accessibilityLabel(label + (delta < 0 ? " −1" : " +1"))
            .accessibilityValue(String(value))
            .accessibilityIdentifier(id + (delta < 0 ? "-Decrement" : "-Increment"))
        }
        return HStack(spacing: 5) {
            Text(axis).foregroundStyle(Theme.secondaryText)
            Text(String(value)).monospacedDigit().frame(minWidth: 38, alignment: .trailing)
            HStack(spacing: 0) {
                button(-1)
                Divider().frame(height: 16)
                button(1)
            }
            .background(Theme.text.opacity(0.12), in: Capsule())
        }
    }
}
