import SwiftUI
import UIKit

extension MacImage {
    // A single-variant cell's ID omits the variant. Its actual UUID survives adding a second version.
    var proofKey: ClientProof.Key { .init(image: id.image, variant: variant ?? id.variant ?? primaryVariant) }
}

@MainActor enum MacProofs {
    static var folder: URL { CatalogSourcesStore.root.appending(path: "MacLibrary/ClientProofs") }

    /// A separate SDR preview has no camera metadata and never clears the last Files or Share receipt.
    static func make(_ rows: [MacImage], source: UUID, store: any MacLibraryData,
                     exporter: ExportService, destination: URL, progress: (Int) -> Void) async throws -> (ClientProof, URL) {
        let revision = store.sourceRevision
        func current() -> Bool {
            store.selectedSourceID == source && store.sourceRevision == revision &&
                !MacExportRun.shared.isRunning && !MacBatchDevelop.shared.isRunning && !exporter.isExporting
        }
        guard current(), rows.allSatisfy({ $0.id.source == source && !$0.isOffline && !$0.isRemoved }) else {
            throw ClientProof.Failure.incomplete
        }
        let batch = try ClientProof(source: source, keys: rows.map(\.proofKey))
        let frames = try await store.frames(forRows: rows)
        try Task.checkCancellation()
        let ids = rows.compactMap { frames[$0.id] }
        let snapshots = exporter.edits(for: ids)
        guard ids.count == rows.count, Set(ids).count == ids.count, snapshots.count == ids.count,
              current() else { throw ClientProof.Failure.incomplete }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let recipe = ExportRecipe(format: .jpeg, size: .longEdge(768), colour: .sRGB)
        var files: [URL] = []
        for (i, id) in ids.enumerated() {
            try Task.checkCancellation()
            progress(i + 1)
            let copy = scratch.appending(path: "\(i).jpg")
            guard current(), let snapshot = snapshots[id], exporter.edits(for: [id])[id]?.edit == snapshot.edit else {
                throw ClientProof.Failure.incomplete
            }
            let made = try await exporter.withPreview(id, recipe: recipe) { item in
                guard item.id == id, item.state == .done, item.withoutLUT == nil,
                      let file = item.file else { throw ClientProof.Failure.incomplete }
                try fm.copyItem(at: file, to: copy)
                return copy
            }
            guard let made else { throw ClientProof.Failure.incomplete }
            files.append(made)
        }
        try Task.checkCancellation()
        let after = exporter.edits(for: ids)
        guard current(), ids.allSatisfy({ snapshots[$0]?.edit == after[$0]?.edit }) else {
            throw ClientProof.Failure.incomplete
        }
        let name = "Proofs-" + batch.id + ".pdf"
        let pdf = scratch.appending(path: name)
        try draw(batch, files: files, to: pdf)
        let root = folder
        let placing = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try batch.save(in: root)
            do {
                try Task.checkCancellation()
                return try MacExportRun.place(pdf, named: name, in: destination)
            } catch {
                try? fm.removeItem(at: root.appending(path: batch.id + ".json"))
                throw error
            }
        }
        let url = try await withTaskCancellationHandler { try await placing.value } onCancel: { placing.cancel() }
        return (batch, url)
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
    @State private var savedName: String?
    @State private var error: String?
    @State private var work: Task<Void, Never>?
    @State private var loading = true
    @State private var progress = ""
    #if DEBUG
    static var checkExport: ((URL) -> Void)?
    static var checkReply: ((String) -> Void)?
    static var checkSelect: (() -> Void)?
    #endif

    private var busy: Bool { loading || work != nil }
    private var rows: [MacImage] { browser.visibleCaptures(store.images) }
    private var chosen: [MacImage] { browser.picked(in: rows) }
    private var canExport: Bool {
        !busy && !chosen.isEmpty && chosen.count == browser.selection.count && store.selectedSourceID == source &&
            !exporter.isExporting && !MacExportRun.shared.isRunning && !MacBatchDevelop.shared.isRunning
    }
    private var batch: ClientProof? { batches.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Client Proofs")).font(.title2.bold())
            HStack {
                Text(L("Numbered PDF") + " · \(chosen.count)").font(.headline)
                Spacer()
                Button { export() } label: {
                    Text(L("Export Proofs…")).foregroundStyle(Theme.onSelection)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canExport)
                .accessibilityIdentifier("proof.export")
            }
            Text(L("The PDF shows photos and codes only. The matching batch stays on this Mac."))
                .font(.callout).foregroundStyle(Theme.secondaryText)
            if work != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress.isEmpty ? L("Numbered PDF") : progress)
                    Button(L("Cancel")) { work?.cancel() }
                }
            }
            if let savedName { Text(L("Saved") + Fmt.dot + savedName).textSelection(.enabled) }
            if let error { Text(error).textSelection(.enabled) }
            Divider()
            if !batches.isEmpty {
                Picker(L("Proof batch"), selection: $selected) {
                    ForEach(batches) { b in
                        let date = b.date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)
                            .locale(Language.shared.current.locale))
                        Text(b.id + "   ·   " + date + "   ·   \(b.keys.count)").tag(b.id)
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
                    matches(batch, rows: rows)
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
                let folder = MacProofs.folder
                batches = try await Task.detached(priority: .userInitiated) { [source] in
                    try ClientProof.saved(in: folder, source: source)
                }.value
                guard !Task.isCancelled, store.selectedSourceID == source else { return }
                selected = batches.first?.id ?? ""
                if !batches.isEmpty { await store.loadAll() }
            } catch { self.error = L("Proof batches could not be read.") }
        }
        #if DEBUG
        .onChange(of: loading, initial: true) { _, loading in
            if !loading, CommandLine.arguments.contains("--variant-check") {
                Self.checkExport = { export(to: $0) }
                Self.checkReply = { reply = $0 }
            }
        }
        .onDisappear { Self.checkExport = nil; Self.checkReply = nil; Self.checkSelect = nil }
        #endif
        .onDisappear { work?.cancel() }
    }

    private func matches(_ batch: ClientProof, rows: [MacImage]) -> some View {
        let result = batch.resolve(reply, in: rows.map(\.proofKey))
        let ids = result.indices.map { rows[$0].id }
        let select = {
            guard !busy, source == store.selectedSourceID, !ids.isEmpty,
                  self.rows.map(\.id) == rows.map(\.id), self.rows.map(\.proofKey) == rows.map(\.proofKey) else { return }
            close(ids)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("Valid codes") + "  \(ids.count)    ·    " + L("Duplicates") + "  \(result.duplicates)")
                Spacer()
                Button(action: select) {
                    Text(L("Select Matches")).foregroundStyle(Theme.onSelection)
                }
                #if DEBUG
                .onChange(of: ids, initial: true) { _, current in
                    if CommandLine.arguments.contains("--variant-check") { Self.checkSelect = current.isEmpty ? nil : select }
                }
                #endif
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

    private func export(to destination: URL? = nil) {
        guard canExport else { return }
        let revision = store.sourceRevision
        let selection = browser.selectionRevision
        let rows = chosen
        savedName = nil
        error = nil
        work = Task {
            defer { work = nil; progress = "" }
            let url: URL
            if let destination { url = destination }
            else if let picked = await MacOpenPanel.chooseFolder(over: MacWindow.main?.keyWindow) { url = picked }
            else { return }
            do {
                try Task.checkCancellation()
                guard revision == store.sourceRevision, selection == browser.selectionRevision,
                      chosen.map(\.proofKey) == rows.map(\.proofKey) else { throw ClientProof.Failure.incomplete }
                let (made, saved) = try await MacProofs.make(rows, source: source, store: store, exporter: exporter,
                                                            destination: url) { i in
                    progress = L("\(i) of \(rows.count)")
                }
                batches.insert(made, at: 0)
                selected = made.id
                reply = ""
                savedName = saved.lastPathComponent
            } catch is CancellationError {
            } catch {
                self.error = L("Proof export failed. Check the originals, LUTs and destination.")
            }
        }
    }
}
