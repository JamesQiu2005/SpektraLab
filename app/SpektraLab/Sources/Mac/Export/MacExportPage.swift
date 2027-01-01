//  MacExportPage.swift — the Mac's one Export page, for the library's chosen pictures and for Develop.
//
//  The owner, 2026-10-24: "Export is simply the existing export page (the one Develop opens: the
//  picture on the left, the panel on the right …), but: move the controls to the left (unified), reuse
//  the library preview code, and sequential batch export should also be there."
//
//  - **Two ways in, one page.** The library's Export icon (the sidebar's tab bar) brings the chosen
//    pictures, in the grid's order (`MacLibraryPage`'s cover, `init(store:images:done:)`); Develop's
//    Export button brings its frame (`SheetRoute.export`, which on the Mac is this page instead of the
//    window's sheet: `SheetHost`, `init(frameIDs:done:)`). A picture of a catalog, a session or a folder
//    that is not a frame yet becomes one here, read in place, as Develop makes it (`frames(for:)`).
//  - **The controls at the left**, in the develop column's width, as the Mac library's sidebar and the
//    Mac develop page keep theirs: the window sheet's own rows — Recipe (`RecipeChips`, every chip whole),
//    Format, Quality (a slider, 2026-11-11), Size (its page, pushed in the column), Colour, the file's
//    estimated size, Naming (`ExportNaming.swift`), Save to — then the batch's progress and the button.
//  - **The library's preview at the right**: `BrowserViewerSplit` for the picture in front, and beside it,
//    when there are several, the chosen pictures as the library's grid (`MacGridCell`) to step through
//    (a click, ← →), with the library's viewer switch (2026-10-25). Every picture is drawn developed, as
//    the canvas has it (`MacShownFrame`). While a batch runs the viewer follows the picture under way, and
//    each cell says how its picture went.
//  - **A batch is one picture at a time, in order** (`MacExportRun`): "3 of 12", Stop, a picture that
//    cannot be read said on its line while the rest go on, each developed again from its original.
//  - **Save to Files is a folder, chosen once** (Finder's open panel, kept for the next batch); each file
//    goes in as its picture finishes. Share hands the batch's files to the system's sheet at the end.
//
//  The window's and the reference device's Export sheet are as they were: this file is the Mac's alone.

import SwiftUI
import UniformTypeIdentifiers

struct MacExportPage: View {
    /// One picture of the page: the library's row (or a frame's, made into one), its frame, and why it has
    /// none where it has none.
    struct Picture: Identifiable, Equatable {
        let id: Int
        let image: MacImage
        let frameID: LibraryFrame.ID?
        var why: String?
    }

    private let store: (any MacLibraryData)?
    private let images: [MacImage]
    private let frameIDs: [LibraryFrame.ID]
    /// Closes the page.
    let done: () -> Void

    /// The library's way in: the chosen pictures, in the grid's order.
    init(store: any MacLibraryData, images: [MacImage], done: @escaping () -> Void) {
        self.store = store
        self.images = images
        self.frameIDs = []
        self.done = done
    }

    /// Develop's way in (and Exporting's): frames of the app's library.
    init(frameIDs: [LibraryFrame.ID], done: @escaping () -> Void) {
        self.store = nil
        self.images = []
        self.frameIDs = frameIDs
        self.done = done
    }

    /// The app's objects, for a way in that does not hand them on: a full-screen cover is a hosting
    /// controller of its own, and the library's cover gives the page none ("No Observable object of type
    /// FrameCatalog", the first run of `--export-check`, 2026-10-24). The root's `SheetHost` sets it.
    @MainActor static weak var app: AppServices?

    var body: some View {
        let loader = MacExportLoader(store: store, images: images, frameIDs: frameIDs, done: done)
        if let app = Self.app { loader.appEnvironment(app) } else { loader }
    }

    /// The library's chosen pictures as frames, made for those without (read in place); one whose file is
    /// not there is left out of the batch and says why.
    static func resolve(_ images: [MacImage], in store: any MacLibraryData) async throws -> [Picture] {
        let made = try await store.frames(for: images.map(\.id), focus: nil).frames
        return images.enumerated().map { i, image in
            let frame = made[image.id]
            // Its disk away, its file gone, or a file the app cannot make a frame of: the line says which.
            let why: String? = frame != nil ? nil
                : image.isOffline ? L("Not connected")
                : !FileManager.default.fileExists(atPath: image.url.path) ? L("Original missing")
                : L("This picture cannot be opened")
            return Picture(id: i, image: image, frameID: frame, why: why)
        }
    }

    /// Frames of the app's library as the page's pictures (the library's own row for each).
    static func pictures(_ ids: [LibraryFrame.ID], in library: FrameCatalog) -> [Picture] {
        ids.compactMap { library.frame($0) }.enumerated().map { i, f in
            Picture(id: i, image: CatalogSourcesStore.row(f, source: CatalogSourcesStore.appLibraryID), frameID: f.id)
        }
    }
}

/// Finds the page's pictures (the library's become frames here), then shows the page.
private struct MacExportLoader: View {
    let store: (any MacLibraryData)?
    let images: [MacImage]
    let frameIDs: [LibraryFrame.ID]
    let done: () -> Void
    typealias Picture = MacExportPage.Picture

    @Environment(FrameCatalog.self) private var library
    @State private var pictures: [Picture]?
    @State private var refusal: String?

    var body: some View {
        Group {
            if let pictures {
                MacExportScreen(pictures: pictures, refusal: refusal, done: done)
            } else {
                ZStack {
                    Theme.background
                    ProgressView().tint(Theme.secondaryText)
                }
                .ignoresSafeArea()
            }
        }
        .task {
            guard pictures == nil else { return }
            if let store {
                do { pictures = try await MacExportPage.resolve(images, in: store) } catch {
                    refusal = error.localizedDescription
                    pictures = images.enumerated().map { Picture(id: $0, image: $1, frameID: nil, why: nil) }
                }
            } else {
                pictures = MacExportPage.pictures(frameIDs, in: library)
            }
            #if DEBUG
            MacExportCheck.pageShown(pictures?.count ?? 0)
            #endif
        }
    }
}

/// The page itself, once its pictures are known.
private struct MacExportScreen: View {
    let pictures: [MacExportPage.Picture]
    let refusal: String?
    let done: () -> Void

    @Environment(FrameCatalog.self) private var library
    @Environment(AppSettings.self) private var settings
    @Environment(ExportService.self) private var exporter
    @Environment(ExportRecipeStore.self) private var recipes
    @Environment(AppServices.self) private var model

    /// The recipe being made; nil until it is changed, which reads the last one (as the sheet does).
    @State private var recipe: ExportRecipe?
    @State private var companion: ExportRecipe?
    @State private var showingReceipts = false
    @State private var printerProof = false
    private enum ProofOverlay { case gamut, difference }
    @State private var overlay: ProofOverlay?
    private func showing(_ kind: ProofOverlay) -> Binding<Bool> {
        Binding(get: { overlay == kind }, set: { overlay = $0 ? kind : nil })
    }
    #if SPK_ENGINE
    @State private var warningArea: ExportGamutWarning.Area?
    #endif
    /// The picture in front (the viewer's); nil after a click on the grid's empty space.
    @State private var focus: Int? = 0
    /// The viewer beside the grid, or the grid alone (the library's switch); kept for the next batch.
    @AppStorage("mac.export.viewerShown") private var viewerShown = true
    /// The cells' size, Mac points, as the library's slider sets its own.
    @State private var cell: Double = 150
    /// Frames whose develop this page has asked for (`want`), by the stamp it asked for: a frame is asked again when
    /// what it needs moves (Settings' RAW decoder), when it is shown again, and by Try Again, never in a loop.
    @State private var asked: [LibraryFrame.ID: String] = [:]
    @State private var requireLUTs = false
    @State private var choosingSize = false
    @State private var picking = false
    /// The folder was asked for by Export: the batch begins once it is chosen.
    @State private var startsAfterPicking = false
    @State private var folder: URL? = MacExportFolder.saved()
    @State private var sharing: [URL] = []
    /// The picture shown's file, estimated (`measureEstimate`); nil while it is worked out.
    @State private var estimate: Int64?
    /// File (the page as it was) or Print Layout (DESIGN 2.5.0 §8.2). Every page opens on File.
    @State private var mode: MacExportMode = .file
    /// Print Layout's sheet; nil until it is changed, which reads the one last exported with (`PrintRecipeStore.last`).
    @State private var layout: PrintLayout?
    /// The print recipe the sheet was taken from.
    @State private var printRecipeID: PrintRecipe.ID?
    /// The preview's guides (never written).
    @State private var guides = true

    private var run: MacExportRun { .shared }
    private var frames: [LibraryFrame] { pictures.compactMap { $0.frameID.flatMap { library.frame($0) } } }
    private var pictureIDs: Set<MacImage.ID> { Set(pictures.map(\.image.id)) }
    /// A batch under way, this page's or one it was opened over (Develop's Exporting).
    private var busy: Bool { run.isRunning || exporter.isExporting }
    /// Results for a finished file batch belong to its selection. A running batch can always be stopped here.
    private var showsRun: Bool {
        run.isRunning || (run.isFinished && (run.recipe?.destination == .share || run.pictureIDs == pictureIDs))
    }

    var body: some View {
        let binding = Binding(get: { recipe ?? opening }, set: { recipe = $0 })
        HStack(spacing: 0) {
            column(binding)
                .frame(width: WindowLayout.columnWidth)
            Rectangle().fill(Theme.wall).frame(width: 1).ignoresSafeArea()
            preview
                #if SPK_ENGINE
                .onPreferenceChange(ExportGamutWarning.AreaPreference.self) { warningArea = $0 }
                #endif
        }
        .background(Theme.background.ignoresSafeArea())
        .appColorScheme()
        .background { keys }
        .sheet(isPresented: $showingReceipts) { receipts }
        .onChange(of: binding.wrappedValue.format) { _, _ in companion = nil }
        .onChange(of: binding.wrappedValue.destination) { _, _ in companion = nil }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            let begins = startsAfterPicking
            startsAfterPicking = false
            guard case .success(let url) = result else { return }
            folder = url
            MacExportFolder.remember(url)
            if begins { start(binding.wrappedValue, folder: url) }
        }
        .sheet(isPresented: Binding(get: { !sharing.isEmpty }, set: { if !$0 { sharing = [] } })) {
            SystemShareSheet(items: sharing).ignoresSafeArea()
        }
        .onAppear {
            covers(true)
            // Files may finish with this page closed. Keep their result for the matching selection.
            if !run.isRunning, run.recipe?.destination != .files { run.reset() }
            if let i = followed { focus = i }
            #if DEBUG
            // `--export-check`: the check presses this page's own Export, with its recipe and folder.
            #if SPK_ENGINE
            if CommandLine.arguments.contains("--export-proof-only") {
                MacExportPreviewCheck.controls = { warning, proof in
                    overlay = warning ? .gamut : nil
                    printerProof = proof
                }
                MacExportPreviewCheck.area = { warningArea }
                MacExportPreviewCheck.showDifference = { overlay = .difference }
            }
            #endif
            if CommandLine.arguments.contains("--export-check-delivery") {
                MacExportCheck.preparePair = { first, second, root in
                    recipe = first
                    folder = root
                    companion = second
                }
                MacExportCheck.showDetails = { showingReceipts = true }
            }
            MacExportCheck.attach { r, f in
                recipe = r
                if let f { folder = f }
                start(r, folder: f)
            }
            // `MacExportPreviewRawCheck`: a click on a cell, and the page's Try Again.
            MacExportPage.focusHook = { focus = $0 }
            MacExportPage.retryHook = { retry($0) }
            // `MacExportPreviewCheck` S: the Size page pushed in the column, and back, as the Size row does.
            MacExportPage.sizeHook = { on in choosingSize = on }
            // `MacPrintLayoutCheck`: the switch, the sheet as the column's rows set it, and the page's own Export.
            MacPrintLayoutCheck.attach(mode: { mode = $0 }, layout: { layout = $0; printRecipeID = nil },
                                       guides: { guides = $0 }, focus: { focus = $0 },
                                       press: { r, f in
                                           recipe = r
                                           if let f { folder = f }
                                           start(r, folder: f)
                                       },
                                       state: { (mode, currentLayout, sheetPlan, buttonTitle(recipe ?? opening), canStart(recipe ?? opening)) })
            #endif
        }
        .onDisappear { covers(false) }
        // While a batch runs the viewer shows the picture under way.
        .onChange(of: run.current?.frameID) { _, _ in if let i = followed { focus = i } }
        .onChange(of: run.isRunning) { was, now in
            guard was, !now, run.recipe?.destination == .share, !run.shareFiles.isEmpty else { return }
            sharing = run.shareFiles
        }
    }

    private var followed: Int? {
        guard run.isRunning, let id = run.current?.frameID else { return nil }
        return pictures.firstIndex { $0.frameID == id }
    }

    /// What the page opens with: the last recipe, and as the saved recipe it is where it still makes
    /// what one of them makes, so that chip is lit (`ExportRecipe.opening`).
    private var opening: ExportRecipe {
        var r = ExportRecipe.opening(settings.recipe)
        if let saved = recipes.saved(as: r)
            ?? recipes.recipes.first(where: { ExportRecipe.opening($0).sameSettings(as: r) }) {
            r.id = saved.id
            r.title = saved.title
        }
        return r
    }

    // MARK: the column

    private func column(_ recipe: Binding<ExportRecipe>) -> some View {
        ZStack {
            if choosingSize {
                ExportSizePage(frames: frames, recipe: recipe, backTitle: L("Export")) {
                    withAnimation(.snappy(duration: 0.3)) { choosingSize = false }
                }
                .transition(.move(edge: .trailing))
                .zIndex(1)
            } else {
                VStack(spacing: 0) {
                    header
                    // File | Print Layout (DESIGN 2.5.0 §8.2): File is the page as it was.
                    SegmentedSwitch(options: MacExportMode.allCases, selection: $mode, title: \.title, height: 30, track: Theme.card)
                        .padding(.horizontal, Theme.Metric.margin)
                        .padding(.bottom, 8)
                        .disabled(busy)
                        .accessibilityIdentifier("export.mode")
                    ScrollView(.vertical) {
                        Group {
                            if mode == .file { controls(recipe) } else { printControls(recipe) }
                        }
                            .disabled(busy)
                            .opacity(busy ? 0.55 : 1)
                    }
                    #if DEBUG
                    .defaultScrollAnchor(CommandLine.arguments.contains("--strict-lut-check") ? .bottom : nil)
                    #endif
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                    footer(recipe.wrappedValue)
                }
                .transition(.move(edge: .leading))
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .clipped()
        .background(Theme.background)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Export")).font(Theme.Font.sheetTitle).foregroundStyle(Theme.text)
                Text(subtitle).font(Theme.Font.sheetSub).foregroundStyle(Theme.dim)
                    .lineLimit(2).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Closing during a batch leaves it running, as the window's Exporting sheet does.
            CloseButton(action: done).accessibilityLabel(L("Close"))
        }
        .padding(.leading, 20)
        .padding(.trailing, 12)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    private func controls(_ recipe: Binding<ExportRecipe>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(L("Recipe")).padding(.horizontal, 20).padding(.top, 6)
            RecipeChips(recipe: recipe, admit: { ExportRecipe.opening($0) }, wraps: true)
                .padding(.top, 10)
            // Quality between Format and Size, a slider (the owner, 2026-11-11); the file's estimated size last.
            GroupBox(radius: 14) {
                ExportRow(label: L("Format"), height: 46) { FormatSwitch(recipe: recipe) }
                    .modifier(Separated())
                QualitySliderRow(recipe: recipe).modifier(Separated())
                ExportSizeRow(size: recipe.wrappedValue.size, value: ExportWords.short(recipe.wrappedValue), line: sizeLine(recipe.wrappedValue)) {
                    withAnimation(.snappy(duration: 0.3)) { choosingSize = true }
                }
                .modifier(Separated())
                ColourRow(recipe: recipe).modifier(Separated())
                if let focused = proofFrame {
                    proofControls(focused, target: CanvasGamut(recipe.wrappedValue.colour)).modifier(Separated())
                }
                if recipe.wrappedValue.byteLimitInEffect == nil {
                    ExportEstimateRow(bytes: estimate, of: frames.count > 1 ? shown?.stem : nil)
                } else {
                    Text(L("Dimensions stay the same. Files over the limit at minimum quality will fail."))
                        .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true).padding(14)
                }
            }
            .padding(.horizontal, Theme.Metric.margin)
            .padding(.top, 18)
            .task(id: estimateKey(recipe.wrappedValue)) { await measureEstimate(recipe.wrappedValue) }
            if recipe.wrappedValue.destination == .files, [.jpeg, .tiff].contains(recipe.wrappedValue.format) {
                companionMenu(recipe.wrappedValue)
            }
            namingAndDestination(recipe)
        }
    }

    /// Use only the visible, focused frame. The naming example may fall back to the first picture.
    private var proofFrame: LibraryFrame? {
        guard mode == .file, pictures.count == 1 || viewerShown, let i = focus, pictures.indices.contains(i),
              !pictures[i].image.isOffline, let id = pictures[i].frameID else { return nil }
        return library.frame(id)
    }

    private var overlayTarget: CanvasGamut? {
        guard overlay != nil, let kept = proofFrame else { return nil }
        let frame = MacShownFrame.of(kept, model: model, pending: true)
        let target = CanvasGamut((recipe ?? opening).colour)
        guard !frame.filmedEdit.holdsLUTForHDR, !frame.isComposite, !frame.edit.printCrop.hasPerspective,
              frame.develop == .developed, target != .proPhoto else { return nil }
        return target
    }

    private func proofControls(_ kept: LibraryFrame, target: CanvasGamut) -> some View {
        let frame = MacShownFrame.of(kept, model: model, pending: true)
        let ready = !frame.filmedEdit.holdsLUTForHDR && !frame.isComposite && frame.develop == .developed && frame.shownDevelop != nil
        return VStack(alignment: .leading, spacing: 8) {
            #if SPK_ENGINE
            if target != .proPhoto {
                Toggle(L("Show out-of-gamut colours"), isOn: showing(.gamut))
                    .font(Theme.Font.ui(13, .medium)).toggleStyle(.switch).controlSize(.small)
                    .disabled(!ready || frame.edit.printCrop.hasPerspective)
                    .accessibilityIdentifier("mac.export.gamutWarning")
                if overlay == .gamut, let area = warningArea, area.frameID == frame.id, area.target == overlayTarget {
                    let label = area.preview ? L("Preview samples") : L("Full-size samples")
                    Text(label + Fmt.dot + GamutWarningMap.areaLabel(area.fraction, locale: .current))
                        .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
                        .accessibilityIdentifier("mac.export.gamutArea")
                }
                Toggle(L("Preview colour differences") + " (ΔE00)", isOn: showing(.difference))
                    .font(Theme.Font.ui(13, .medium)).toggleStyle(.switch).controlSize(.small)
                    .disabled(!ready || frame.edit.printCrop.hasPerspective)
                    .accessibilityIdentifier("mac.export.proofDifference")
            }
            #endif
            Button { printerProof = true } label: {
                Label(L("Printer proof"), systemImage: "printer")
                    .font(Theme.Font.ui(13, .medium)).frame(minHeight: 26)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.accent)
            .disabled(!ready)
            .accessibilityIdentifier("mac.export.printerProof")
            .sheet(isPresented: $printerProof) {
                MacPrinterProof(frame: frame, live: MacShownFrame.live(kept, model: model), gamut: target).id(frame.id)
            }
            if frame.filmedEdit.holdsLUTForHDR {
                Text(L("Proofing is available for SDR previews."))
                    .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.vertical, 10).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func companionMenu(_ first: ExportRecipe) -> some View {
        let other: ExportRecipe.Format = first.format == .jpeg ? .tiff : .jpeg
        let choices = recipes.recipes.filter { $0.format == other && !$0.isRefused }
        let fallback = ExportRecipe.builtIn.filter { $0.format == other }
        return Menu {
            Button(L("Off")) { companion = nil }
            Divider()
            ForEach(choices.isEmpty ? fallback : choices) { saved in
                let spec = ExportRecipe.opening(saved)
                Button {
                    var file = spec
                    file.destination = .files
                    companion = file
                } label: {
                    let title = spec.name + Fmt.dot + ExportWords.short(spec) + spec.limitSuffix
                    if companion?.id == spec.id { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Also export")).font(Theme.Font.ui(13, .medium)).foregroundStyle(Theme.text)
                    if let companion {
                        Text(companion.builtName + Fmt.dot + ExportWords.short(companion) + companion.limitSuffix)
                            .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                if companion == nil { Text(L("Off")).foregroundStyle(Theme.secondaryText) }
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Theme.dim)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("export.companion")
        .padding(.horizontal, Theme.Metric.margin)
        .padding(.top, 10)
    }

    private var receipts: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Export details")).font(Theme.Font.ui(17, .semibold))
                Spacer()
                Button(L("Done")) { showingReceipts = false }
            }
            .padding()
            List(run.receipts) { line in
                VStack(alignment: .leading, spacing: 5) {
                    if case .saved(let url) = line.state {
                        HStack {
                            Text(url.lastPathComponent).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                            Spacer()
                            Text(url.deletingLastPathComponent().lastPathComponent)
                                .font(Theme.Font.ui(12, .semibold)).foregroundStyle(Theme.accent)
                        }
                        if let info = line.details {
                            Text("\(info.size.width) × \(info.size.height) px" + Fmt.dot + "\(info.depth) bit" + Fmt.dot + info.profile)
                                .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
                            Text(info.iccBytes == 0 ? L("No embedded ICC profile") : "ICC" + Fmt.dot + Fmt.thousands(info.iccBytes) + " B")
                                .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
                        }
                    } else {
                        Text(line.name)
                        Text(line.problem ?? L("Stopped. ")).foregroundStyle(Theme.danger)
                    }
                }
            }
        }
        .appColorScheme()
    }

    /// Print Layout's column: the sheet's rows, then the File page's own Format, Quality, Colour, Naming and Save to.
    private func printControls(_ recipe: Binding<ExportRecipe>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MacPrintLayoutRows(layout: Binding(get: { currentLayout }, set: { layout = $0 }), recipeID: $printRecipeID)
            MacPrintFileRows(recipe: recipe, anyHDR: frames.contains { $0.filmedEdit.holdsLUTForHDR })
            namingAndDestination(recipe)
        }
    }

    private func lutWarning(_ frame: LibraryFrame) -> String? {
        switch LUTLibrary.shared.state(of: frame.edit.requiredExportLUT) {
        case .missing(let name): L("Missing: \(name)")
        case .loading: L("Loading LUTs")
        default: nil
        }
    }

    /// Naming, Save to and the note under them: File's, and Print Layout's too.
    @ViewBuilder private func namingAndDestination(_ recipe: Binding<ExportRecipe>) -> some View {
        Group {
            // The file's name (issue #111): 1.x's four parts, and the name the picture shown gets.
            SectionLabel(L("Naming")).padding(.horizontal, 20).padding(.top, 24)
            GroupBox(radius: 14) {
                ExportNamingBox(recipe: recipe, sample: sampleName(mode == .printLayout ? recipe.wrappedValue.forSheet : recipe.wrappedValue))
            }
            .padding(.horizontal, Theme.Metric.margin)
            .padding(.top, 10)
            let referenced = frames.filter { $0.edit.requiredExportLUT != nil }
            if !referenced.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(L("Exclude photos with missing LUTs"), isOn: $requireLUTs)
                        .font(Theme.Font.ui(13, .medium))
                        .disabled(busy)
                        .accessibilityIdentifier("export.requireLUTs")
                        #if DEBUG
                        .onAppear {
                            if CommandLine.arguments.contains("--strict-lut-check") {
                                MacExportPage.strictHook = { r, f in
                                    requireLUTs = true
                                    recipe.wrappedValue = r
                                    folder = f
                                    start(r, folder: f)
                                }
                            }
                        }
                        #endif
                    ForEach(referenced) { frame in
                        if let warning = lutWarning(frame) {
                            Text(frame.stem + Fmt.dot + warning)
                                .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, Theme.Metric.margin)
                .padding(.top, 16)
            }
            SectionLabel(L("Save to")).padding(.horizontal, 20).padding(.top, 24)
            SegmentedSwitch(options: ExportRecipe.Destination.allCases, selection: recipe.destination,
                            title: \.shownTitle, height: 32, track: Theme.card)
                .padding(.horizontal, Theme.Metric.margin)
                .padding(.top, 10)
            if recipe.wrappedValue.destination == .files {
                GroupBox(radius: 14) { folderRow }
                    .padding(.horizontal, Theme.Metric.margin)
                    .padding(.top, 10)
            }
            Note((mode == .printLayout ? L("Every sheet develops its picture again from the original. ")
                                       : L("Every size develops again from the original. "))
                 + (FeatureFlags.backgroundFinish ? L("You can leave the app while it works.")
                                                  : L("Keep SpektraLab open while it works.")))
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 20)
        }
    }

    /// The folder the batch goes into: chosen once, kept for the next.
    private var folderRow: some View {
        Button {
            startsAfterPicking = false
            picking = true
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("Folder")).font(Theme.Font.ui(14, .semibold)).foregroundStyle(Theme.text)
                    // The whole place, in as many lines as it takes: never cut (2026-09-28, no "…").
                    Text(folder.map { MacExportFolder.place($0) } ?? L("Choose a Folder…"))
                        .font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.dim)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Chevron()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressStyle(scale: 1))
        .accessibilityIdentifier("mac.export.folder")
    }

    // MARK: the batch and the button

    private func footer(_ recipe: ExportRecipe) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsRun { progress }
            if let refusal {
                Text(L(shown: refusal)).font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // An export waits for Develop with Defaults, as it waits for another export (DESIGN 2.5.0 §5).
            if !busy, MacBatchDevelop.shared.isRunning {
                Text(L("Wait for Develop with Defaults to finish, or stop it.")).font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if busy {
                CapsuleButton(title: L("Stop"), primary: false, height: 48) {
                    if run.isRunning { run.stop() } else { exporter.stop() }
                }
            } else {
                CapsuleButton(title: buttonTitle(recipe), height: 48, enabled: canStart(recipe) && !MacBatchDevelop.shared.isRunning) { start(recipe) }
                    .accessibilityIdentifier("export.go")
            }
        }
        .padding(.horizontal, Theme.Metric.margin)
        .padding(.top, 12)
        .padding(.bottom, 16)
        .background(Theme.background)
        .overlay(alignment: .top) { Rectangle().fill(Theme.wall).frame(height: 1) }
    }

    /// "Exporting  3 of 12", the bar, the picture under way; when it has ended, what it came to; and every
    /// picture that did not go, with why.
    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            if run.isFinished, let recipe = run.recipe, recipe.destination == .files {
                Text(L("Last export") + Fmt.dot + (run.companion.map { recipe.format.rawValue + " + " + $0.format.rawValue } ?? recipe.builtName))
                    .font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(run.isRunning ? L("Exporting") : summary)
                    .font(Theme.Font.ui(13, .semibold)).foregroundStyle(Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if run.isRunning { Text(run.countText).font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.dim) }
            }
            // A picture written without its LUT, which is missing (DESIGN 2.5.0 §7). Said only while LUTs are offered
            // (`FeatureFlags.luts`, off in 2.5.0: §18): the picture is the canvas's, which draws it without the LUT too.
            if FeatureFlags.luts, !run.isRunning, let lut = run.missingLUTLine(library) {
                Text(lut).font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("export.missingLUT")
            }
            if run.isRunning || run.recipe?.destination != .files {
                ProgressView(value: run.lines.isEmpty ? 0 : run.fraction).tint(Theme.accent)
            }
            if run.isRunning, let line = run.current {
                Text(line.name + Fmt.dot + words(line))
                    .font(Theme.Font.ui(12, .medium)).foregroundStyle(Theme.accent)
                    .lineLimit(1).minimumScaleFactor(0.75)
            }
            ForEach(run.problems.prefix(run.companion == nil ? 5 : 1)) { line in
                // The system detail can contain a long path in a different language. Keep it
                // in the receipt so it can never displace the controls in a compact window.
                let why = line.problem ?? ""
                let placement = L("The file could not be written")
                Text(line.name + Fmt.dot + (run.companion != nil && why.hasPrefix(placement) ? placement : why))
                    .font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.danger)
                    .lineLimit(run.companion == nil ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if run.companion == nil, run.problems.count > 5 {
                Text(L("\(run.problems.count - 5) more")).font(Theme.Font.ui(11.5, .medium)).foregroundStyle(Theme.danger)
            }
            if run.pictureIDs == pictureIDs, !run.restoredSlots(in: library).isEmpty {
                Button(L("Retry with restored LUTs in original folder")) {
                    run.retryRestoredLUTs(in: library, exporter: exporter)
                }
                .font(Theme.Font.ui(12.5, .semibold)).foregroundStyle(Theme.accent)
                .buttonStyle(.plain).disabled(busy || MacBatchDevelop.shared.isRunning)
                .accessibilityIdentifier("export.retryLUTs")
            }
            if run.isFinished, run.companion != nil {
                HStack {
                    Button(L("Export details")) { showingReceipts = true }
                        .accessibilityIdentifier("export.receipts")
                    if run.pictureIDs == pictureIDs, !run.retryable.isEmpty {
                        Spacer()
                        Button(L("Retry unfinished files")) { run.retryDelivery(exporter: exporter) }
                            .disabled(busy || MacBatchDevelop.shared.isRunning)
                            .accessibilityIdentifier("export.retryDelivery")
                    }
                }
                .font(Theme.Font.ui(12.5, .semibold)).foregroundStyle(Theme.accent)
                .buttonStyle(.plain)
            }
            if run.isFinished, let folder = run.folder, run.saved > 0 {
                Button(L("Show in Finder")) { UIApplication.shared.open(folder) }
                    .font(Theme.Font.ui(12.5, .semibold)).foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
                    .help(MacExportFolder.place(folder))
            }
        }
        .padding(.bottom, 4)
    }

    /// What a line under way is doing.
    private func words(_ line: MacExportRun.Line) -> String {
        switch line.state {
        case .waiting(let why): why.isEmpty ? L("Waiting its turn") : why
        case .running: run.layout != nil ? L("Developing its picture for the sheet")
            : L("Developing at \(ExportWords.size(run.specification(for: line)?.size ?? .full, capped: nil))")
        default: ""
        }
    }

    /// What the ended batch came to: "11 of 12 saved to Export." (the folder by its name: the Folder row
    /// above says where it is).
    private var summary: String {
        let made = run.saved, all = run.lines.count
        let stopped = run.wasStopped ? L("Stopped. ") : ""
        guard made > 0 else { return stopped + L("No file was made.") }
        if let folder = run.folder {
            let place = folder.lastPathComponent
            return stopped + (all == 1 ? L("Saved to \(place).") : L("\(made) of \(all) saved to \(place)."))
        }
        return stopped + (all == 1 ? L("The file is ready to share.") : L("\(made) of \(all) ready to share."))
    }

    /// "_DSC0061  ·  1 frame", "3 frames".
    private var subtitle: String {
        pictures.count == 1 ? (frames.first?.stem ?? pictures[0].image.fileName) + Fmt.dot + L("1 frame")
            : L("\(pictures.count) frames")
    }

    /// The picture the page is about: the one in front, or the first of the batch with a frame.
    private var shown: LibraryFrame? {
        if let i = focus, pictures.indices.contains(i), let id = pictures[i].frameID, let f = library.frame(id) { return f }
        return frames.first
    }

    /// The name the picture shown gets with `recipe` (`ExportRecipe.Naming`), as `ExportService.start` makes it.
    private func sampleName(_ recipe: ExportRecipe) -> String {
        guard let f = shown else {
            return recipe.fileName(StockCatalog.shared.namingContext(originalName: pictures.first.map { ($0.image.fileName as NSString).deletingPathExtension } ?? "_DSC0001",
                                                                     params: FilmParams()))
        }
        var r = recipe
        r.size = exporter.prepared(f, recipe).size
        return r.fileName(StockCatalog.shared.namingContext(originalName: f.stem, params: f.edit.params, variant: exporter.variantNumber(f.id)))
    }

    /// What the estimate depends on: the picture shown and its develop, and what the recipe makes of it.
    private func estimateKey(_ recipe: ExportRecipe) -> String {
        guard recipe.byteLimitInEffect == nil, let f = shown else { return "none" }
        let out = exporter.outputSize(f, recipe)
        return [f.id.uuidString, f.shownDevelop?.stamp ?? "-", recipe.format.rawValue, recipe.colour.rawValue,
                "\(recipe.format.takesQuality ? recipe.quality : 0)",
                "\(out.width)x\(out.height)"].joined(separator: "|")
    }

    /// The estimate for the picture shown (`ExportEstimate`), measured on its kept develop, a moment after
    /// the recipe stops moving: a dragged slider measures where it lands.
    private func measureEstimate(_ recipe: ExportRecipe) async {
        guard recipe.byteLimitInEffect == nil, let f = shown, let source = (f.shownDevelop?.picture ?? f.picture).fileURL else { estimate = nil; return }
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let prepared = exporter.prepared(f, recipe)
        let bytes = await ExportEstimate.bytes(source: source, metadataFrom: prepared.source, recipe: recipe,
                                               output: prepared.plan.output)
        guard !Task.isCancelled else { return }
        estimate = bytes
    }

    /// The file's real size, as the sheet's Size row says it (`FullExport.sizeLine`).
    private func sizeLine(_ recipe: ExportRecipe) -> String {
        // A print size with neither measure makes nothing: the row says why, and Export waits.
        if recipe.isRefused { return L("Give the print a width, a height or both.") }
        guard frames.count == 1, let frame = frames.first else {
            return L("\(frames.count) frames, each at \(ExportWords.size(recipe.size, capped: nil))")
        }
        let out = exporter.outputSize(frame, recipe)
        let held: String = switch exporter.limit(frame, recipe) {
        case .device?: L(", this Mac's limit")
        case nil: ""
        }
        // The tag the file is written with (2.5.0), from the same plan: lower than asked where the picture is smaller.
        let tag = exporter.prepared(frame, recipe).plan.resolution.map { Fmt.dot + ExportWords.ppiText($0.ppi) } ?? ""
        return out.text + Fmt.dot + Fmt.megapixels(out.megapixels) + tag + held
    }

    /// "Export 12 MP", "Export" at full size, "Export 3" (the sheet's words); Print Layout's "Export Sheet", "Export 3 Sheets".
    private func buttonTitle(_ recipe: ExportRecipe) -> String {
        if mode == .printLayout { return pictures.count > 1 ? L("Export \(frames.count) Sheets") : L("Export Sheet") }
        if companion != nil && recipe.destination == .files { return L("Export \(frames.count * 2)") }
        if pictures.count > 1 { return L("Export \(frames.count)") }
        return recipe.size == .full ? L("Export") : L("Export \(ExportWords.short(recipe.size))")
    }

    /// Export: the batch, one picture at a time (`MacExportRun`). `chosen` is a folder just picked, before
    /// the page's own state has it.
    /// Whether Export can begin: pictures to make, and a size (File) or a sheet (Print Layout) that can be made. A sheet
    /// that cannot is said under the preview, and every value is kept.
    private func canStart(_ recipe: ExportRecipe) -> Bool {
        guard !frames.isEmpty else { return false }
        if mode == .printLayout { return sheetPlan.map { $0.refusal == nil } ?? false }
        return !recipe.isRefused
    }

    /// The sheet the page works on: the one being made, or the one last exported with, or the first print recipe's.
    private var currentLayout: PrintLayout {
        layout ?? model.printRecipes.last ?? model.printRecipes.recipes.first?.layout ?? PrintLayout()
    }

    /// The sheet's one plan for the picture shown (`ExportService.sheet`): what the preview draws and the file is.
    private var sheetPlan: PrintSheetPlan? {
        guard let f = shown else { return nil }
        return exporter.sheet(f, (recipe ?? opening).forSheet, layout: currentLayout).plan
    }

    private func start(_ recipe: ExportRecipe, folder chosen: URL? = nil) {
        guard canStart(recipe) else { return }
        let folder = chosen ?? self.folder
        // Files with no folder yet (or one that has gone): Finder's panel first, then the batch.
        if recipe.destination == .files, folder.map({ FileManager.default.fileExists(atPath: $0.path) }) != true {
            startsAfterPicking = true
            picking = true
            return
        }
        settings.recipe = recipe
        let leftOut = pictures.compactMap { p -> MacExportRun.LeftOut? in
            p.why.map { .init(name: p.image.fileName, why: $0) }
        }
        if mode == .printLayout {
            // One sheet a picture, in the page's order: the sheet's recipe is the File page's, in JPEG or TIFF.
            let sheet = currentLayout
            model.printRecipes.remember(sheet)
            run.start(frames.map(\.id), leftOut: leftOut, recipe: recipe.forSheet, folder: folder, exporter: exporter, sheet: sheet,
                      pictureIDs: pictureIDs, requireLUTs: requireLUTs)
            return
        }
        if let companion, recipe.destination == .files, let folder {
            run.startPair(frames.map(\.id), leftOut: leftOut, recipe: recipe, also: companion, folder: folder,
                          exporter: exporter, pictureIDs: pictureIDs, requireLUTs: requireLUTs)
            return
        }
        run.start(frames.map(\.id), leftOut: leftOut, recipe: recipe, folder: folder, exporter: exporter, pictureIDs: pictureIDs, requireLUTs: requireLUTs)
    }

    /// The page lies over a develop page's canvas, or has left it: the frames with a page open on them are told, so
    /// their pass carries what the canvas's own overlay draws (`OpenFrameSession.canvasCovered`).
    private func covers(_ on: Bool) {
        // The Export page is a way out of 修复's page (DESIGN 2.5.0 §1): the marks waiting are developed, once, so the
        // preview is not the deferred picture. The export itself never reads it (it renders its own snapshot of the edit).
        if on { for f in frames { model.openSession(f.id)?.developRepairsNow() } }
        #if DEBUG
        guard MacExportPage.coversCanvas || !on else { return }
        #endif
        for f in frames { model.openSession(f.id)?.canvasCovered = on }
    }

    // MARK: the preview

    /// The library's viewer and browser (the owner, 2026-10-25: "the way export preview works should be
    /// like the main library"): the picture in front large, and beside it the batch as the grid's cells,
    /// under a header with the library's switch (`MacViewerGlyph`) — the viewer put away, the grid takes
    /// the room. One picture is the viewer alone. Each picture is drawn developed, as the canvas has it
    /// (`MacShownFrame`) — with Edit's layer by the open page's own pass where a page is open on it (issue
    /// #148), by its edited copy otherwise; one with no develop yet has its develop asked as it comes into
    /// view, and wears the develop ring over its camera's preview until it lands (`want`).
    /// The grid's width beside the viewer: the library's browser width — but on Print Layout never so wide that the sheet
    /// is left less than `sheetRoom`, where its two lines and Show guides are said whole (2026-11-25 review: at 120 % in
    /// Chinese the grid left the sheet about 150 pt, the paper line cut to "4…" and the picture's line one character a
    /// row). File keeps the split it always had.
    private func gridWidth(beside whole: CGFloat) -> CGFloat {
        let browser = MacMetric.pt(MacLibraryBrowser.shared.browserWidth)
        guard mode == .printLayout else { return browser }
        #if DEBUG
        if MacPrintLayoutCheck.gridTakesItsWidth { return browser }
        #endif
        let width = max(min(browser, whole - 1 - MacMetric.pt(MacExportPage.sheetRoom)), MacMetric.pt(MacExportPage.leastGrid))
        #if DEBUG
        MacPrintLayoutCheck.gridAtItsLeast = width <= MacMetric.pt(MacExportPage.leastGrid)
        #endif
        return width
    }

    private var preview: some View {
        VStack(spacing: 0) {
            if pictures.count > 1 {
                previewHeader
                Rectangle().fill(Theme.wall).frame(height: 1)
                if viewerShown {
                    GeometryReader { g in
                        HStack(spacing: 0) {
                            viewer
                            Rectangle().fill(Theme.wall).frame(width: 1)
                            grid.frame(width: gridWidth(beside: g.size.width))
                        }
                    }
                } else {
                    grid
                }
            } else {
                viewer
            }
        }
        .onChange(of: focus, initial: true) { _, i in if let i, pictures.indices.contains(i) { want(pictures[i], .shown) } }
        // What the picture in front needs moved under the page (Settings' RAW decoder, a develop that landed or ended).
        .onChange(of: focusedNeed) { _, _ in if let i = focus, pictures.indices.contains(i) { want(pictures[i], .changed) } }
        // The pictures as the recipe's colour space holds them (`CanvasGamut`): switching the recipe from
        // Display P3 to sRGB shows the sRGB file's colours before it is written (2.2.1).
        .environment(\.gamutProof, CanvasGamut((recipe ?? opening).colour))
    }

    /// The picture in front: the library's viewer (File), or its sheet (Print Layout), drawn from the sheet's one plan.
    @ViewBuilder private var viewer: some View {
        if mode == .printLayout {
            MacPrintSheetPreview(plan: sheetPlan, frame: shown.map { MacShownFrame.of($0, model: model, pending: true) },
                                 live: shown.flatMap { MacShownFrame.live($0, model: model) }, guides: $guides)
        } else {
            BrowserViewerSplit(image: focus.flatMap { pictures.indices.contains($0) ? pictures[$0].image : nil }, open: { _ in },
                               retry: { retry($0) }, warningTarget: overlay == .gamut ? overlayTarget : nil,
                               differenceTarget: overlay == .difference ? overlayTarget : nil)
        }
    }

    /// The switch, the count, the cells' size: the library's header, for the batch.
    private var previewHeader: some View {
        HStack(spacing: MacMetric.pt(8)) {
            Button { viewerShown.toggle() } label: { MacViewerGlyph(on: viewerShown) }
                .buttonStyle(.plain)
                .help(L("Viewer"))
                .accessibilityLabel(L("Viewer"))
                .accessibilityAddTraits(viewerShown ? .isSelected : [])
                .accessibilityIdentifier("mac.export.viewer")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(L("\(pictures.count) frames")).font(MacMetric.font(13, .semibold)).foregroundStyle(Theme.text)
                .fixedSize().layoutPriority(1)
            HStack(spacing: MacMetric.pt(5)) {
                Image(systemName: "photo").font(MacMetric.font(9)).foregroundStyle(Theme.dim)
                Slider(value: $cell, in: MacMetric.cellRange)
                    .frame(width: MacMetric.pt(100))
                    .controlSize(.mini)
                    .accessibilityLabel(L("Thumbnail Size"))
                Image(systemName: "photo").font(MacMetric.font(13)).foregroundStyle(Theme.dim)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, MacMetric.pt(10))
        .frame(height: MacMetric.pt(MacMetric.gridHeader))
        .background(Theme.panel)
    }

    /// The batch as the grid's cells, the one in front framed; each says how its export went. A click puts
    /// a picture in front; a click on the empty space puts none (as the library's grid, 2026-10-25).
    private var grid: some View {
        GeometryReader { geo in
            let layout = MacGridLayout(width: geo.size.width, cell: cell, count: pictures.count)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVGrid(columns: layout.items, alignment: .leading, spacing: layout.gap) {
                        ForEach(pictures) { p in
                            MacGridCell(image: p.image, side: layout.side, selected: p.id == focus, focused: p.id == focus)
                                .overlay(alignment: .topTrailing) { badge(p).padding(MacMetric.pt(8)) }
                                .modifier(MacClick { _ in focus = p.id })
                                .onAppear { want(p, .shown) }
                                .onChange(of: need(p)) { _, _ in want(p, .changed) }
                                .id(p.id)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(p.image.fileName)
                                .accessibilityAddTraits(p.id == focus ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { focus = p.id }
                                .accessibilityIdentifier("mac.export.cell")
                        }
                    }
                    .padding(layout.gap)
                    .frame(minHeight: geo.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .modifier(MacEmptyClick(layout: layout) { focus = nil })
                }
                .scrollIndicators(.automatic)
                .onChange(of: focus) { _, i in
                    guard let i else { return }
                    withAnimation(.easeOut(duration: 0.2)) { reader.scrollTo(i) }
                }
            }
        }
        .background(Theme.background)
    }

    /// Why the page asks for a picture's develop: it came into view (focus, a cell's appearance), what it needs moved
    /// under the page, or Try Again.
    enum Asking { case shown, changed, retry }

    /// What a picture's develop depends on that can move while the page is open: Settings' RAW decoder (every RAW's stamp
    /// names it), the develop kept, whether one is under way or failed, and whether a develop page holds the frame.
    private func need(_ p: MacExportPage.Picture) -> String {
        guard let id = p.frameID, let f = library.frame(id) else { return "" }
        let state: String = switch f.develop {
        case .developed: "done"
        case .failed: "failed"
        case .queued, .waiting, .developing: "busy"
        }
        return [settings.rawDecoder.rawValue, f.developed?.stamp ?? "-", state, model.openSession(id) == nil ? "" : "open"]
            .joined(separator: "|")
    }
    private var focusedNeed: String { focus.flatMap { pictures.indices.contains($0) ? need(pictures[$0]) : nil } ?? "" }

    /// A picture shown with no develop of its own, or with one its edit no longer makes: its develop, as the Light Table
    /// asks one for a film it lays down (`MacRenderCache.tableWants`). A frame with a develop page open on it has that
    /// page's (`MacShownFrame`); one the engine cannot read (its disk away) keeps its preview, and the develop is not
    /// queued (`AppServices.queueDevelop`).
    ///
    /// **When it is asked** (2.5.0, docs/rfc/2026-11-22-libraw-export-preview.md). Until 2.5.0 once per page: Settings'
    /// RAW decoder moved under the page, a frame busy when it was asked, or a develop stopped, and the picture stayed the
    /// other decoder's (or none) for as long as the page was open, said as developed. Now by the stamp asked for:
    /// - `.shown` (it came into view) asks whenever the frame needs a develop and none is under way — a develop the
    ///   Mac's Stop took off is asked again only when the picture is brought into view again, so Stop is not undone;
    /// - `.changed` asks where the stamp it needs is not the one last asked for (the decoder moved; a develop that was
    ///   under way when the page asked has landed of another stamp);
    /// - a develop that failed is not asked again by itself, for the same stamp: the viewer says why, with Try Again
    ///   (`.retry`, `MacDevelopFailure`).
    private func want(_ p: MacExportPage.Picture, _ why: Asking) {
        guard let id = p.frameID, let f = library.frame(id), !f.isComposite,
              model.darkroom.makesPictures, model.openSession(id) == nil, !f.develop.isBusy else { return }
        // A develop whose file is missing (`DevelopedPicture.isMissing`) is none.
        guard model.darkroom.needsDevelop(f) else { return }
        let stamp = model.darkroom.stamp(f, edit: f.edit, longEdge: f.previewDevelopLongEdge(f.edit), evenAway: true) ?? ""
        #if DEBUG
        // `--export-preview-check-break asked`: 2.4.2's rule, each frame asked once for as long as the page is open.
        if MacExportPage.asksOnce, asked[id] != nil, why != .retry { return }
        #endif
        let failed: Bool = { if case .failed = f.develop { true } else { false } }()
        if why != .retry, asked[id] == stamp, failed || why == .changed { return }
        asked[id] = stamp
        model.develop(id)
    }

    /// Try Again, for a picture whose develop failed: asked again whatever was asked before.
    private func retry(_ id: LibraryFrame.ID) {
        if let session = model.openSession(id) { session.sourceChanged(); return }
        guard let p = pictures.first(where: { $0.frameID == id }) else { return }
        want(p, .retry)
    }

    /// A cell's corner: under way, saved, not saved or never begun, stopped. Nothing before a batch, but
    /// for a picture that cannot go at all.
    @ViewBuilder private func badge(_ p: MacExportPage.Picture) -> some View {
        let batchState = showsRun ? p.frameID.flatMap { run.line(for: $0)?.state } : nil
        let state = batchState ?? p.why.map { .leftOut($0) }
        switch state {
        case .running(let progress)?:
            ProgressRing(progress: progress.fraction, diameter: MacMetric.pt(16), lineWidth: 2)
        case .saved?:
            Image(systemName: "checkmark.circle.fill").font(MacMetric.font(13)).foregroundStyle(Theme.accent)
        case .failed?, .leftOut?:
            Image(systemName: "exclamationmark.triangle.fill").font(MacMetric.font(12)).foregroundStyle(Theme.danger)
        case .stopped?:
            Image(systemName: "minus.circle.fill").font(MacMetric.font(13)).foregroundStyle(Theme.secondaryText)
        case .waiting?, nil:
            // No batch yet: a picture whose develop failed says so on its cell too (the viewer says why).
            if let id = p.frameID, case .failed? = library.frame(id)?.develop {
                Image(systemName: "exclamationmark.triangle.fill").font(MacMetric.font(12)).foregroundStyle(Theme.danger)
                    .accessibilityLabel(L("Could not develop"))
            }
        }
    }

    // MARK: keys

    /// Page actions commit focused fields first; arrows keep their normal text-editing guard.
    private var keys: some View {
        Group {
            HiddenKeyEquivalent(title: L("Previous"), key: .leftArrow, enabled: !choosingSize) { focus = max((focus ?? 1) - 1, 0) }
            HiddenKeyEquivalent(title: L("Next"), key: .rightArrow, enabled: !choosingSize) {
                focus = min((focus ?? -1) + 1, pictures.count - 1)
            }
        }
        .macPageActions(confirmTitle: L("Export"), confirmEnabled: !choosingSize && !busy && canStart(recipe ?? opening),
                        cancelEnabled: !choosingSize, confirm: { start(recipe ?? opening) }, cancel: done)
        .accessibilityHidden(true)
    }
}

extension MacExportPage {
    /// On Print Layout with several pictures: the sheet's least room beside the grid, and the grid's least, Mac points
    /// at 100 % (`MacExportScreen.gridWidth`).
    static let sheetRoom: CGFloat = 340
    static let leastGrid: CGFloat = 150
}

#if DEBUG
extension MacExportPage {
    /// A check's switch (`MacExportPreviewCheck`, `--export-preview-check-break marks`): off, the page tells no
    /// session that it covers its canvas, as 2.4.2 told none.
    static var coversCanvas = true
    /// The page in front's picture put in front, as a click on its cell does (`MacExportPreviewRawCheck`).
    static var focusHook: ((Int?) -> Void)?
    /// The page's Try Again for a picture whose develop failed (`MacExportPreviewRawCheck`); nil where it offers none.
    static var retryHook: ((LibraryFrame.ID) -> Void)?
    /// The page in front's Size page pushed (true) or popped (`MacExportPreviewCheck` S).
    static var sizeHook: ((Bool) -> Void)?
    static var strictHook: ((ExportRecipe, URL) -> Void)?
    /// A check's switch: on, the page asks each frame's develop once for as long as it is open, as 2.4.2's did.
    static var asksOnce = false
}
#endif

/// The hairline under a row of the box, as the sheet draws it (`ExportSheet`'s `separated`).
private struct Separated: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) { RowSeparator(leading: 14).offset(y: 0.5) }
    }
}
