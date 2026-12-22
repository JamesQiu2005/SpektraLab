import SwiftUI
import UIKit

extension MacImage {
    // A single-variant cell's ID omits the variant. Its actual UUID survives adding a second version.
    var proofKey: ClientProof.Key { .init(image: id.image, variant: variant ?? id.variant ?? primaryVariant) }
}

@MainActor enum MacProofs {
    static var folder: URL { CatalogSourcesStore.root.appending(path: "MacLibrary/ClientProofs") }

    static func make(_ rows: [MacImage], source: UUID, store: any MacLibraryData,
                     exporter: ExportService, destination: URL) async throws -> ClientProof {
        guard store.selectedSourceID == source, rows.allSatisfy({ $0.id.source == source }),
              exporter.batch == nil else { throw ClientProof.Failure.incomplete }
        let batch = try ClientProof(source: source, keys: rows.map(\.proofKey))
        let frames = try await store.frames(forRows: rows)
        try Task.checkCancellation()
        let ids = rows.compactMap { frames[$0.id] }
        guard ids.count == rows.count, Set(ids).count == ids.count, store.selectedSourceID == source,
              exporter.batch == nil else { throw ClientProof.Failure.incomplete }
        exporter.start(ids, recipe: ExportRecipe(format: .jpeg, size: .longEdge(768), colour: .sRGB))
        guard let token = exporter.batch?.folder else { throw ClientProof.Failure.incomplete }
        defer {
            if exporter.batch?.folder == token {
                if exporter.isExporting { exporter.stop() }
                exporter.clear()
            }
        }
        while exporter.batch?.folder == token && exporter.isExporting {
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard let made = exporter.batch, made.folder == token, made.items.map(\.id) == ids,
              made.files.count == ids.count, made.items.allSatisfy({ $0.withoutLUT == nil }),
              store.selectedSourceID == source else { throw ClientProof.Failure.incomplete }
        let name = "Proofs-" + batch.id + ".pdf"
        let pdf = token.appending(path: name)
        try draw(batch, files: made.files, to: pdf)
        try batch.save(in: folder)
        do {
            _ = try MacExportRun.place(pdf, named: name, in: destination)
        } catch {
            try? FileManager.default.removeItem(at: folder.appending(path: batch.id + ".json"))
            throw error
        }
        return batch
    }

    /// Three columns by four rows on A4. Only the batch codes travel to the client.
    static func draw(_ batch: ClientProof, files: [URL], to pdf: URL) throws {
        let page = CGRect(x: 0, y: 0, width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: page)
        var count = 0
        try renderer.writePDF(to: pdf) { context in
            for i in files.indices {
                autoreleasepool {
                    if i % 12 == 0 {
                        context.beginPage()
                        let heading = "SPEKTRALAB    /    " + batch.id + "     ·     \(i / 12 + 1) / \((files.count + 11) / 12)"
                        (heading as NSString).draw(at: CGPoint(x: 25, y: 19), withAttributes: [
                            .font: UIFont.monospacedSystemFont(ofSize: 10, weight: .medium), .foregroundColor: UIColor.darkGray])
                    }
                    guard let image = UIImage(contentsOfFile: files[i].path), image.size.width > 0, image.size.height > 0 else { return }
                    let box = CGRect(x: 25 + 185 * (i % 3), y: 48 + 193 * ((i % 12) / 3), width: 175, height: 160)
                    let scale = min(box.width / image.size.width, box.height / image.size.height)
                    let w = image.size.width * scale, h = image.size.height * scale
                    image.draw(in: CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h))
                    let code = batch.code(i) as NSString
                    let style: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                                                                .foregroundColor: UIColor.black]
                    code.draw(at: CGPoint(x: box.midX - code.size(withAttributes: style).width / 2, y: box.maxY + 6), withAttributes: style)
                    count += 1
                }
            }
        }
        guard count == batch.keys.count, let document = CGPDFDocument(pdf as CFURL),
              document.numberOfPages == (count + 11) / 12 else { throw ClientProof.Failure.incomplete }
    }
}

struct ClientProofSheet: View {
    let store: any MacLibraryData
    let browser: MacLibraryBrowser
    let exporter: ExportService
    let source: UUID
    let close: ([MacImage.ID]) -> Void

    @State private var batches: [ClientProof] = []
    @State private var selected = ""
    @State private var reply = ""
    @State private var message = ""
    @State private var work: Task<Void, Never>?
    @State private var loading = true

    private var busy: Bool { loading || work != nil }
    private var chosen: [MacImage] { browser.picked(in: store.images) }
    private var batch: ClientProof? { batches.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Client Proofs")).font(.title2.bold())
            HStack {
                Text(L("Numbered PDF") + " · \(chosen.count)").font(.headline)
                Spacer()
                Button(L("Export Proofs…")) { export() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || chosen.isEmpty || chosen.count != browser.selection.count || exporter.batch != nil)
                    .accessibilityIdentifier("proof.export")
            }
            Text(L("The PDF shows photos and codes only. The matching batch stays on this Mac."))
                .font(.callout).foregroundStyle(Theme.secondaryText)
            if work != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(exporter.batch?.countText ?? L("Numbered PDF"))
                    Button(L("Cancel")) { work?.cancel() }
                }
            }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
            Divider()
            if !batches.isEmpty {
                Picker(L("Proof batch"), selection: $selected) {
                    ForEach(batches) { b in
                        Text(b.id + "   ·   " + b.date.formatted(date: .abbreviated, time: .shortened) + "   ·   \(b.keys.count)").tag(b.id)
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("proof.batch")
                HStack {
                    Text(L("Paste complete codes, separated by spaces or commas.")).font(.callout)
                    Spacer()
                    Button(L("Paste")) {
                        if let text = UIPasteboard.general.string { reply = text }
                    }.accessibilityIdentifier("proof.paste")
                }
                TextEditor(text: $reply).font(.body.monospaced()).autocorrectionDisabled()
                    .textInputAutocapitalization(.never).frame(minHeight: 70, maxHeight: 86)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.wall))
                    .accessibilityLabel(L("Client codes")).accessibilityIdentifier("proof.codes")
                if let batch {
                    matches(batch, rows: store.images)
                }
            }
            if batches.isEmpty { Spacer(minLength: 0) }
            HStack {
                Spacer()
                Button(L("Close")) { close([]) }.keyboardShortcut(.cancelAction).disabled(busy)
            }
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.panel).foregroundStyle(Theme.text)
        .interactiveDismissDisabled(busy)
        .task {
            defer { loading = false }
            do {
                batches = try ClientProof.saved(in: MacProofs.folder, source: source)
                selected = batches.first?.id ?? ""
                if !batches.isEmpty { await store.loadAll() }
            } catch { message = L("Proof batches could not be read.") }
        }
        .onDisappear { work?.cancel() }
    }

    private func matches(_ batch: ClientProof, rows: [MacImage]) -> some View {
        let result = batch.resolve(reply, in: rows.map(\.proofKey))
        let ids = result.indices.map { rows[$0].id }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("Valid codes") + "  \(ids.count)    ·    " + L("Duplicates") + "  \(result.duplicates)")
                Spacer()
                Button(L("Select Matches")) {
                    guard source == store.selectedSourceID, !ids.isEmpty,
                          store.images.map(\.id) == rows.map(\.id), store.images.map(\.proofKey) == rows.map(\.proofKey) else { return }
                    close(ids)
                }
                .disabled(busy || ids.isEmpty || source != store.selectedSourceID)
                .buttonStyle(.borderedProminent).accessibilityIdentifier("proof.select")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !result.invalid.isEmpty { Text(L("Invalid or different batch") + " · " + result.invalid.joined(separator: ", ")) }
                    if !result.unavailable.isEmpty { Text(L("Missing or filtered out") + " · " + result.unavailable.joined(separator: ", ")) }
                    ForEach(result.indices, id: \.self) { i in
                        Text(rows[i].fileName + "  ·  v\(rows[i].variantNumber)")
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }
    }

    private func export() {
        let rows = chosen
        message = ""
        work = Task {
            defer { work = nil }
            guard let url = await MacOpenPanel.chooseFolder() else { return }
            do {
                let made = try await MacProofs.make(rows, source: source, store: store, exporter: exporter, destination: url)
                batches.insert(made, at: 0)
                selected = made.id
                reply = ""
                message = L("Saved") + " · Proofs-" + made.id + ".pdf"
            } catch is CancellationError {
            } catch {
                message = L("Proof export failed. Check the originals, LUTs and destination.")
            }
        }
    }
}
