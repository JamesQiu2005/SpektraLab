// EnlargerPrintStrip.swift — independent SDR prints from a single, unchanged edit.
import SwiftUI

struct PrintStrip: Identifiable {
    var id: LibraryFrame.ID { frame.id }
    enum Choice: Hashable {
        case brightness(Double)
        case paper(String)
    }

    let frame: LibraryFrame
    let edit: FrameEdit

    @MainActor init?(session: OpenFrameSession) {
        guard let frame = session.frame, !frame.isComposite, !frame.isDemo else { return nil }
        let edit = session.edit
        guard edit.appliesFilm, !StockCatalog.shared.isScanned(edit.params), !edit.params.digitalIntermediate else { return nil }
        self.frame = frame
        self.edit = edit
    }

    var brightness: [Choice] {
        (-2...2).map { offset in
            let stops = edit.params.printBrightnessStops + Double(offset) / 3
            // Three successive thirds from ±2 can land one ulp beyond ±3.
            // Keep the centre untouched and leave genuinely out-of-range prints unavailable.
            if offset != 0, abs(abs(stops) - 3) <= 3.0.ulp { return .brightness(stops.rounded()) }
            return .brightness(stops)
        }
    }

    var papers: [String] {
        let catalog = StockCatalog.shared
        return catalog.papers.map(\.id).filter { catalog.canPrint(film: edit.params.filmStock, on: $0) }
    }

    func candidate(_ choice: Choice) -> FrameEdit? {
        var next = edit
        switch choice {
        case .brightness(let stops):
            guard (-3.0...3.0).contains(stops) else { return nil }
            next.params.printBrightnessStops = stops
        case .paper(let id):
            guard papers.contains(id), next.params.print(on: id) else { return nil }
        }
        return next
    }

    /// Decoding can report As Shot values and exposure provenance while the strip is open.
    /// Compare the user's edit as history does, and reject a relink even if the edit stayed put.
    @MainActor func isCurrent(in session: OpenFrameSession) -> Bool {
        guard session.isHeld, let now = session.frame, now.id == frame.id,
              now.developSource == frame.developSource, now.assetIdentifier == frame.assetIdentifier,
              now.originalSize == frame.originalSize, !now.isComposite else { return false }
        let original = DevelopRevision(edit: edit, pair: nil, sourceDecodes: [:])
        return original.isSameEdit(as: session.historySnapshot())
    }

    @MainActor func apply(_ choice: Choice, to session: OpenFrameSession) -> Bool {
        guard !session.exportHolds(), isCurrent(in: session), let next = candidate(choice) else { return false }
        if next.params != edit.params { session.change { $0.params = next.params } }
        return true
    }

    /// Intersect in image coordinates, then round outwards once for all five prints.
    static func crop(_ image: CGImage, to selection: CGRect) -> CGImage? {
        let unit = selection.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !unit.isEmpty else { return nil }
        let box = unit.applying(CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height))).integral
        return image.cropping(to: box)
    }

    /// Use the export's crop, scene planes, finished layers and colour transform. No output file,
    /// page develop, or library update. The caller runs only one frame at a time.
    @MainActor func render(_ choice: Choice, model: AppServices, edge: Int = 1440) async -> CGImage? {
        guard !Task.isCancelled, model.darkroom.makesPictures, let next = candidate(choice) else { return nil }
        let drawn = next.drawnAdjustments
        if drawn.enabled, let lut = drawn.lut, lut.acts, LUTRegistry.shared.availability(lut.id) != .present { return nil }
        var sample = frame
        sample.edit = next
        let recipe = ExportRecipe(format: .tiff, size: .longEdge(edge), colour: .displayP3, destination: .files)
        let made = model.exporter.prepared(sample, recipe)
        guard let source = made.source else { return nil }
        let plan = made.plan
        let planes = SceneLayerWire.priced(next.layers, source: sample.originalSize)
        let job = RenderJob(frameID: sample.id, kind: .export, tier: made.fromPreview ? .preview : .full,
                            canvas: plan.engineCanvas, what: sample.fileName, decodesOriginal: true,
                            bandable: !plan.engineCuts, original: plan.decoded, opens: plan.opens,
                            scenePlanes: planes.planes, scenePlaneBytes: planes.bytes)
        let order = ExportOrder(format: recipe.format, colour: recipe.colour, quality: recipe.quality,
                                url: nil, metadataFrom: nil, adjustments: next.editPassActs ? drawn : nil,
                                layers: next.editPassActs ? model.finishedLayers(sample) : nil, printCrop: plan.printCrop)
        let room = model.darkroom, queue = model.scheduler
        guard room.prepareExport(job, frame: sample, source: source, isRAW: made.isRAW, plan: plan, order: order) else { return nil }
        let id = queue.submit(job)
        let outcome = await withTaskCancellationHandler {
            await queue.outcome(of: id)
        } onCancel: {
            Task { @MainActor in queue.cancel(id) }
        }
        let image = room.takeCard(id)
        _ = room.takeExport(id)
        room.forget(id)
        guard !Task.isCancelled, case .finished = outcome else { return nil }
        return image
    }
}

/// Keep the original whole print visible. The row below compares only the selected detail.
struct PrintStripPage: View {
    let session: OpenFrameSession
    let strip: PrintStrip
    @Environment(AppServices.self) private var model
    let close: () -> Void
    @State private var comparePaper = false
    @State private var paperIDs: [String] = []
    @State private var images: [PrintStrip.Choice: CGImage] = [:]
    @State private var failed: Set<PrintStrip.Choice> = []
    @State private var selection = CGRect(x: 0.30, y: 0.30, width: 0.40, height: 0.40)
    private struct Request: Equatable {
        let row: [PrintStrip.Choice]
        let generation: Int
    }
    @State private var generation = 0

    private var current: PrintStrip.Choice { strip.brightness[2] }
    private var row: [PrintStrip.Choice] {
        comparePaper ? paperIDs.map(PrintStrip.Choice.paper) : strip.brightness
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(L("Test strip")).font(Theme.Font.ui(17, .semibold))
                Spacer()
                Picker(L("Compare"), selection: $comparePaper) {
                    Text(L("Brightness")).tag(false)
                    Text(L("Paper")).tag(true)
                }
                .pickerStyle(.segmented).frame(maxWidth: 260)
                .disabled(paperIDs.count < 2)
                .accessibilityIdentifier("printStrip.mode")
                Spacer()
                Button(L("Cancel")) { close() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("printStrip.cancel")
            }
            if let image = images[current] {
                GeometryReader { proxy in
                    let scale = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
                    let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                    overview(image, size: size).frame(width: proxy.size.width, height: proxy.size.height)
                }
                .frame(minHeight: 130).layoutPriority(1)
                Text(L("Drag over a detail, then choose a print to apply it."))
                    .font(Theme.Font.ui(12)).foregroundStyle(Theme.secondaryText)
                HStack(alignment: .top, spacing: 6) {
                    ForEach(Array(row.enumerated()), id: \.offset) { index, choice in
                        cell(index, choice)
                    }
                }
            } else if !failed.contains(current) {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !strip.isCurrent(in: session) {
                Text(L("The photo changed. Reopen the test strip.")).foregroundStyle(Theme.danger)
            } else if session.exportHolds() {
                Text(L("This picture is being exported. Its edit waits until the export is done."))
                    .foregroundStyle(Theme.secondaryText)
            } else if !failed.isEmpty {
                Button(L("Try Again")) { failed.removeAll(); generation += 1 }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.panel)
        .foregroundStyle(Theme.text)
        .onAppear {
            let here = strip.edit.params.printStock
            paperIDs = Array(([here] + strip.papers.filter { $0 != here }).prefix(3))
        }
        .task(id: Request(row: row, generation: generation)) { await load() }
    }

    @MainActor private func load() async {
        let needed = [current] + row
        images = images.filter { needed.contains($0.key) }
        failed = []
        for choice in needed where images[choice] == nil && !failed.contains(choice) {
            guard !Task.isCancelled, strip.isCurrent(in: session) else { return }
            guard strip.candidate(choice) != nil else { continue }
            let image = await strip.render(choice, model: model)
            guard !Task.isCancelled else { return }
            if let image { images[choice] = image }
            else { failed.insert(choice) }
        }
    }

    private func overview(_ image: CGImage, size: CGSize) -> some View {
        Image(decorative: image, scale: 1).resizable()
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .topLeading) {
                Rectangle().strokeBorder(Theme.accent, lineWidth: 2)
                    .background(Rectangle().strokeBorder(.black.opacity(0.6), lineWidth: 4))
                    .frame(width: selection.width * size.width, height: selection.height * size.height)
                    .offset(x: selection.minX * size.width, y: selection.minY * size.height)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2).onChanged { drag in
                let x = min(size.width, max(0, drag.location.x))
                let y = min(size.height, max(0, drag.location.y))
                let box = CGRect(x: drag.startLocation.x, y: drag.startLocation.y,
                                 width: x - drag.startLocation.x, height: y - drag.startLocation.y).standardized
                guard box.width >= 6, box.height >= 6 else { return }
                selection = box.applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
            })
            .accessibilityIdentifier("printStrip.region")
    }

    private func cell(_ index: Int, _ choice: PrintStrip.Choice) -> some View {
        let valid = strip.candidate(choice) != nil
        let detail = images[choice].flatMap { PrintStrip.crop($0, to: selection) }
        let label: String
        let selected: Bool
        switch choice {
        case .brightness(let stops):
            label = Fmt.signed(stops, decimals: 2) + " EV"
            selected = choice == current
        case .paper(let id):
            label = StockCatalog.shared.stock(id)?.name ?? id
            selected = id == strip.edit.params.printStock
        }
        return VStack(spacing: 5) {
            Button {
                if strip.apply(choice, to: session) { close() }
            } label: {
                ZStack {
                    Rectangle().fill(Theme.background)
                    if let detail {
                        Image(decorative: detail, scale: 1).resizable().scaledToFit()
                    } else if !valid {
                        Image(systemName: "minus.circle").foregroundStyle(Theme.dim)
                    } else if failed.contains(choice) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.danger)
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 180)
                .overlay(Rectangle().strokeBorder(selected ? Theme.accent : .clear, lineWidth: 2))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(detail == nil || session.exportHolds() || !strip.isCurrent(in: session))
            .accessibilityLabel(label)
            .accessibilityIdentifier("printStrip.apply.\(index)")
            if case .paper(let id) = choice {
                Menu {
                    ForEach(strip.papers, id: \.self) { paper in
                        Button(StockCatalog.shared.stock(paper)?.name ?? paper) { paperIDs[index] = paper }
                            .disabled(paperIDs.contains(paper))
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(label).lineLimit(2).minimumScaleFactor(0.8)
                        Image(systemName: "chevron.down")
                    }
                }
                .id(id)
                .accessibilityIdentifier("printStrip.paper.\(index)")
            } else {
                Text(label).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(valid ? (selected ? Theme.accent : Theme.text) : Theme.dim)
            }
        }
        .font(Theme.Font.ui(12, .semibold))
        .frame(maxWidth: .infinity)
    }
}
