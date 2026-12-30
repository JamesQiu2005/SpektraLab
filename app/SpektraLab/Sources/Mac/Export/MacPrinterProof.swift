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
                    Text(L("Printer proof")).font(Theme.Font.ui(17, .semibold))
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
                    .font(Theme.Font.ui(13, .medium)).lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(profile.lastPathComponent)
            }
            HStack(spacing: 18) {
                Button(L("Choose printer ICC…")) { picking = true }
                    .buttonStyle(.bordered).controlSize(.small)
                    .font(Theme.Font.ui(13, .medium))
                    .accessibilityIdentifier("mac.proof.choose")
                Spacer()
                Toggle(L("Show original preview"), isOn: $compare).disabled(result == nil)
                    .font(Theme.Font.ui(13, .medium)).controlSize(.small)
                    .accessibilityIdentifier("mac.proof.compare")
            }
            Picker(L("Rendering intent"), selection: $intent) {
                Text(L("Relative colorimetric")).tag(PrinterProof.Intent.relative)
                Text(L("Perceptual")).tag(PrinterProof.Intent.perceptual)
            }.pickerStyle(.segmented)
            Text(L("SDR preview only. Export settings and pixels stay unchanged."))
                .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
        }
        .padding(20).background(Theme.sheet).foregroundStyle(Theme.text).appColorScheme()
        .fileImporter(isPresented: $picking, allowedContentTypes: ["icc", "icm"].compactMap { UTType(filenameExtension: $0) }) { selection in
            guard case .success(let url) = selection else { return }
            profile = url
            restart()
        }
        .onChange(of: intent) { _, _ in restart() }
        #if DEBUG && SPK_ENGINE
        .onAppear {
            if CommandLine.arguments.contains("--export-proof-only") {
                MacExportPreviewCheck.pick = { url, mode in
                    profile = url
                    intent = mode
                    restart()
                }
                MacExportPreviewCheck.state = { (result != nil, message, intent, compare) }
                MacExportPreviewCheck.showOriginal = { compare = $0 }
            }
        }
        .onDisappear {
            MacExportPreviewCheck.pick = nil
            MacExportPreviewCheck.state = nil
            MacExportPreviewCheck.showOriginal = nil
        }
        #endif
        .task(id: request) { await render() }
        .onChange(of: GamutProof.shared.ready.contains(gamut)) { _, ready in
            if ready && original == nil && profile != nil { restart() }
        }
    }

    private func restart() {
        compare = false
        result = nil
        message = nil
        request = UUID()
    }

    /// Unlike a browsing tile, proofing cannot reuse an earlier adjustment while the new copy is pending.
    @MainActor static func preview(_ frame: LibraryFrame, live: Layer2Live?) async -> CGImage? {
        guard !frame.filmedEdit.holdsLUTForHDR, !frame.isComposite, frame.develop == .developed,
              let develop = frame.shownDevelop else { return nil }
        if let live, live.isActive { return live.renderedNow(maxPixel: 2048) }
        let picture = frame.edit.finishedActs(isComposite: false) ? Layer2Copies.shared.currentPicture(frame) : develop.picture
        guard let picture else { return nil }
        return await ThumbnailStore.shared.image(picture, maxPixel: 2048)?.cgImage
    }

    private func render() async {
        guard let profile else { message = L("Choose a printer and paper ICC profile."); return }
        guard !frame.filmedEdit.holdsLUTForHDR, !frame.isComposite, frame.develop == .developed,
              frame.shownDevelop != nil else { message = L("Preview unavailable"); return }
        if original == nil {
            let source = await Self.preview(frame, live: live)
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
            let info = try profile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, size <= PrinterProof.maximumProfileBytes else {
                throw PrinterProof.Failure.invalidProfile
            }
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
