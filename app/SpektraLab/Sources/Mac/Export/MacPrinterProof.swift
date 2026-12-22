// MacPrinterProof.swift — judge a single finished frame without changing its file recipe.
import SwiftUI
import UniformTypeIdentifiers

struct MacPrinterProof: View {
    let frame: LibraryFrame
    let live: Layer2Live?
    let gamut: CanvasGamut

    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var profile: URL?
    @State private var intent = PrinterProof.Intent.relative
    @State private var original: CGImage?
    @State private var result: CGImage?
    @State private var message: String?
    @State private var compare = false
    @State private var request = UUID()

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                VStack(alignment: .leading) {
                    Text(L("Printer proof")).font(.headline)
                    Text(frame.fileName + " · " + gamut.title).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                CloseButton { dismiss() }.accessibilityLabel(L("Close"))
            }
            ZStack {
                Theme.wall
                if let image = compare ? original : result, let develop = frame.shownDevelop {
                    let size = CGSize(width: develop.size.width, height: develop.size.height)
                    GeometryPicture(geometry: frame.edit.printCrop.onFinished(size), imageSize: size) { _ in
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    }
                } else if let message {
                    Text(message).padding().multilineTextAlignment(.center)
                } else {
                    ProgressView()
                }
            }
            if let profile {
                Text(profile.lastPathComponent)
                    .font(.subheadline).lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(profile.lastPathComponent)
            }
            HStack {
                Button(L("Choose printer ICC…")) { picking = true }
                    .accessibilityIdentifier("mac.proof.choose")
                Spacer()
                Toggle(L("Show original preview"), isOn: $compare).disabled(result == nil)
                    .accessibilityIdentifier("mac.proof.compare")
            }
            Picker(L("Rendering intent"), selection: $intent) {
                Text(L("Relative colorimetric")).tag(PrinterProof.Intent.relative)
                Text(L("Perceptual")).tag(PrinterProof.Intent.perceptual)
            }.pickerStyle(.segmented)
            Text(L("SDR preview only. Export settings and pixels stay unchanged."))
                .font(.caption).foregroundStyle(Theme.dim)
        }
        .padding(20).background(Theme.panel).foregroundStyle(Theme.text)
        .fileImporter(isPresented: $picking, allowedContentTypes: ["icc", "icm"].compactMap { UTType(filenameExtension: $0) }) { selection in
            guard case .success(let url) = selection else { return }
            profile = url
            restart()
        }
        .onChange(of: intent) { _, _ in restart() }
        .task(id: request) { await render() }
    }

    private func restart() {
        compare = false
        result = nil
        message = nil
        request = UUID()
    }

    private func render() async {
        guard let profile else { message = L("Choose a printer and paper ICC profile."); return }
        guard !frame.edit.hdr, !frame.isComposite, frame.develop == .developed,
              let develop = frame.shownDevelop else { message = L("Preview unavailable"); return }
        if original == nil {
            let source: CGImage?
            if let live, live.isActive {
                source = live.renderedNow(maxPixel: 2048)
            } else {
                let picture = frame.edit.finishedActs(isComposite: false) ? Layer2Copies.shared.served(frame) : develop.picture
                guard let picture else { message = L("Preview unavailable"); return }
                source = await ThumbnailStore.shared.image(picture, maxPixel: 2048)?.cgImage
            }
            guard !Task.isCancelled else { return }
            guard let source else { message = L("Preview unavailable"); return }
            let canvas = GamutProof.shared.proofed(source, gamut)
            guard !gamut.proofs || canvas !== source else { message = L("Preview unavailable"); return }
            original = canvas
        }
        guard let original else { return }
        let job = Task.detached(priority: .userInitiated) { [intent] in
            let scoped = profile.startAccessingSecurityScopedResource()
            defer { if scoped { profile.stopAccessingSecurityScopedResource() } }
            let file = try FileHandle(forReadingFrom: profile)
            defer { try? file.close() }
            let data = try file.read(upToCount: PrinterProof.maximumProfileBytes + 1) ?? Data()
            try Task.checkCancellation()
            return try PrinterProof.render(original, profile: data, intent: intent)
        }
        do {
            let proof = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            if !Task.isCancelled { result = proof }
        } catch {
            guard !Task.isCancelled else { return }
            switch error {
            case PrinterProof.Failure.notPrinter: message = L("Choose an RGB or CMYK printer profile.")
            case PrinterProof.Failure.missingTransform: message = L("This profile lacks the required rendering tables.")
            default: message = L("Cannot use this ICC profile. Choose another file.")
            }
        }
    }
}
