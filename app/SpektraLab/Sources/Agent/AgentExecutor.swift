//  AgentExecutor.swift — what an agent's call does, in the running app, on its main actor
//  (ARCHITECTURE.md §7.16; the tools are `AgentTools`).
//
//  Every call goes through the app's own objects and their own calls, the ones the window's controls
//  use: the library is `model.macLibrary` (`CatalogSourcesStore`, MAC-LIBRARY-DATA.md §2), a frame's
//  edit is changed by `AppServices.change` (through its develop page's session when one is open, which
//  also asks the develop), an export is a `MacExportRun` batch over the window's `ExportService`. So
//  nothing an agent does is a second way of doing it, and the window shows it as it happens: a listing
//  selects what it lists.
//
//  The rules, in order, for every call:
//  1. **Access** (`AppSettings.agentAccess`, Settings › General › Agents), read now: off refuses
//     everything, the listings included — the person's library is theirs to open to a program.
//  2. **The schema** (`AgentTools.validate`), whole.
//  3. **An export batch under way** refuses what would change a frame or make files from one
//     (`AgentTool.touchesFrames`).
//  4. **What the library must say** — the source, the pictures, the film and the paper — is looked up
//     and checked for *every* argument before the first change.
//
//  **Deletion is the catalog's Trash only**: `trash_images` and `restore_images` are `setTrashed`, which
//  moves no file. Nothing here calls `moveToSystemTrash`, empties a Trash, or removes a file or a
//  source. A Capture One source is read one way; the store's own refusals pass through. `render_preview`
//  takes no path: its file is the export service's own temporary one, discarded once read (`withPreview`).
//
//  **A refused call leaves nothing behind**: whatever can refuse is asked before a frame is made
//  (`ensuredFrame`), and a tool refuses what the window's own control would not do.

import CoreGraphics
import Foundation

@MainActor
struct AgentExecutor {
    let model: AppServices
    private var store: CatalogSourcesStore { model.macLibrary }

    static let accessOff = "Agent access is off: turn it on in Settings › General › Agents"

    /// One call as the socket hands it: the reply object (`ok`, then `result`, or `refused` and `error`).
    func reply(_ name: String, _ arguments: JSONValue?) async -> JSONValue {
        do {
            let result = try await run(name, arguments)
            Log.note(.app, "agent call", ["tool": name, "ok": true])
            return ["ok": true, "result": result]
        } catch let e as AgentError {
            Log.note(.app, "agent call", ["tool": name, "ok": false, "refused": e.isRefusal])
            return ["ok": false, "refused": .bool(e.isRefusal), "error": .string(e.description)]
        } catch {
            let e = Self.classify(error)
            Log.note(.app, "agent call", ["tool": name, "ok": false, "refused": e.isRefusal])
            return ["ok": false, "refused": .bool(e.isRefusal), "error": .string(e.description)]
        }
    }

    /// The library's own errors as an agent's: what the caller can fix is a refusal.
    static func classify(_ error: Error) -> AgentError {
        if let e = error as? AgentError { return e }
        if let e = error as? MacLibraryError {
            switch e {
            case .offline, .unreadable: return .failed(e.localizedDescription)
            default: return .refused(e.localizedDescription)
            }
        }
        if let e = error as? LibraryError {
            switch e.code {
            case .notFound, .invalidParams, .readOnly, .unsupported, .exists, .inUse, .ambiguous, .crossVolume, .conflict:
                return .refused(e.message)
            default: return .failed(e.message)
            }
        }
        return .failed(error.localizedDescription)
    }

    func run(_ name: String, _ arguments: JSONValue?) async throws -> JSONValue {
        guard model.settings.agentAccess else { throw AgentError.refused(Self.accessOff) }
        let a = try AgentTools.validate(name, arguments)
        if AgentTools.named(name)?.touchesFrames == true, MacExportRun.shared.isRunning || model.exporter.isExporting {
            throw AgentError.refused("An export is under way in SpektraLab. Try again when it has finished.")
        }
        // The library is lazy until a view starts it; a hidden launch may have shown none yet.
        if !["list_stocks", "list_recipes", "list_luts"].contains(name) { await store.start() }
        switch name {
        case "list_sources": return listSources()
        case "open_source": return try await openSource(a)
        case "create_catalog", "create_session": return try await create(a, session: name == "create_session")
        case "list_collections": return try await listCollections(a)
        case "list_images": return try await listImages(a)
        case "import_images": return try await importImages(a)
        case "trash_images", "restore_images": return try await trash(a, name == "trash_images")
        case "set_rating": return try await setRating(a)
        case "set_color_label": return try await setColorLabel(a)
        case "list_recipes": return listRecipes()
        case "export_images": return try await export(a)
        case "list_stocks": return listStocks()
        case "list_luts": return await listLUTs()
        case "get_develop": return try await getDevelop(a)
        case "set_decode": return try await setDecode(a)
        case "set_develop": return try await setDevelop(a)
        case "set_edit": return try await setEdit(a)
        case "set_geometry": return try await setGeometry(a)
        case "render_preview": return try await renderPreview(a)
        default: throw AgentError.refused("No tool named \(name).")
        }
    }

    // MARK: - sources

    private func listSources() -> JSONValue {
        ["sources": .array(store.sources.filter { $0.kind != .appLibrary }.map(sourceJSON))]
    }

    private func sourceJSON(_ s: MacSource) -> JSONValue {
        let status: String
        var problem: JSONValue = .null
        switch s.status {
        case .unknown: status = "not_opened"
        case .ready: status = "ready"
        case .offline: status = "offline"
        case .busy: status = "busy"
        case .inUse: status = "in_use"
        case .failed(let why): status = "failed"; problem = .string(why)
        }
        return ["id": .string(s.id.uuidString), "name": .string(s.name), "kind": .string(Self.kindName(s.kind)),
                "status": .string(status), "problem": problem, "image_count": s.imageCount.map { .number(Double($0)) } ?? .null,
                "read_only": .bool(s.isReadOnly), "accepts_imports": .bool(s.acceptsImports),
                "selected": .bool(s.id == store.selectedSourceID), "path": s.path.map(JSONValue.string) ?? .null]
    }

    private static func kindName(_ k: MacSource.Kind) -> String {
        switch k {
        case .appLibrary: "app_library"
        case .catalog: "catalog"
        case .session: "session"
        case .captureOneCatalog: "capture_one_catalog"
        case .captureOneSession: "capture_one_session"
        case .folder: "folder"
        }
    }

    /// The named source, or the selected one.
    private func source(_ raw: String?) throws -> MacSource {
        if let raw {
            guard let id = UUID(uuidString: raw), let s = store.sources.first(where: { $0.id == id && $0.kind != .appLibrary }) else {
                throw AgentError.refused("No source \(raw): list_sources gives their ids.")
            }
            return s
        }
        guard let s = store.selectedSource, s.kind != .appLibrary else {
            throw AgentError.refused("No source is selected: name one (list_sources), or open_source first.")
        }
        return s
    }

    /// The source selected in the window, as a listing needs it; a source that would not open says why.
    private func selected(_ s: MacSource) async throws -> MacSource {
        // Not selected, or selected and not ready: opened here, and waited for. Just after a launch the window's
        // own `start()` may still be opening the last source (its status not yet known), and a call that only
        // read the status then was refused for a source that opened a moment later (seen 2026-11-09).
        if store.selectedSourceID != s.id || store.sources.first(where: { $0.id == s.id })?.status != .ready {
            await store.select(source: s.id)
        }
        let now = store.sources.first { $0.id == s.id } ?? s
        guard now.status == .ready else {
            throw AgentError.failed("\(now.name) could not be opened" + (store.activity.problem.map { ": \($0)" } ?? "."))
        }
        return now
    }

    private func openSource(_ a: [String: JSONValue]) async throws -> JSONValue {
        switch (a["id"]?.string, a["path"]?.string) {
        case (let id?, nil):
            let s = try await selected(try source(id))
            return ["source": sourceJSON(s)]
        case (nil, let path?):
            let url = try Self.absolute(path, "path")
            guard FileManager.default.fileExists(atPath: url.path) else { throw AgentError.refused("Nothing is at \(url.path).") }
            let s = try await store.open(url)
            return ["source": sourceJSON(store.sources.first { $0.id == s.id } ?? s)]
        default:
            throw AgentError.refused("open_source needs one of id or path.")
        }
    }

    private func create(_ a: [String: JSONValue], session: Bool) async throws -> JSONValue {
        let name = a["name"]!.string!.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains("/"), !name.hasPrefix(".") else { throw AgentError.refused("name must be a plain name, with no / and no leading dot.") }
        let folder = try Self.absolute(a["folder"]!.string!, "folder")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw AgentError.refused("No folder at \(folder.path).")
        }
        let s = session ? try await store.newSession(named: name, in: folder) : try await store.newCatalog(named: name, in: folder)
        return ["source": sourceJSON(store.sources.first { $0.id == s.id } ?? s)]
    }

    // MARK: - collections and images

    private func listCollections(_ a: [String: JSONValue]) async throws -> JSONValue {
        let s = try await selected(try source(a["source"]?.string))
        var rows: [JSONValue] = []
        func walk(_ cs: [MacCollection], _ depth: Int) {
            for c in cs {
                rows.append(["id": .string(c.id), "name": .string(c.title), "kind": .string(Self.kindName(c.kind)),
                             "depth": .number(Double(depth)), "image_count": c.imageCount.map { .number(Double($0)) } ?? .null,
                             "selected": .bool(c.id == store.selectedCollectionID)])
                walk(c.children, depth + 1)
            }
        }
        walk(store.tree.fixed, 0)
        walk(store.tree.user, 0)
        walk(store.tree.folders, 0)
        return ["source": .string(s.id.uuidString), "collections": .array(rows)]
    }

    private static func kindName(_ k: MacCollection.Kind) -> String {
        switch k {
        case .allImages: "all_images"
        case .recentImports: "recent_imports"
        case .recentCaptures: "recent_captures"
        case .trash: "trash"
        case .inLibrary: "in_library"
        case .project: "project"
        case .group: "group"
        case .album: "album"
        case .smartAlbum: "smart_album"
        case .folder: "folder"
        case .other(let raw): raw
        }
    }

    private func listImages(_ a: [String: JSONValue]) async throws -> JSONValue {
        let s = try await selected(try source(a["source"]?.string))
        let offset = Int(a["offset"]?.number ?? 0)
        let limit = Int(a["limit"]?.number ?? 100)
        let collection = a["collection"]?.string ?? store.tree.defaultSelection
        if let c = a["collection"]?.string, store.tree.find(c) == nil {
            throw AgentError.refused("No collection \(c) in \(s.name): list_collections gives their ids.")
        }
        // The filter is the call's, whole: what it does not name is cleared, so a listing never depends on
        // a tick the person left in the window.
        var q = store.query.cleared
        q.text = a["text"]?.string ?? ""
        if let r = a["min_rating"]?.number, r > 0 { q.minimumRating = Int(r) }
        if case .array(let names)? = a["color_labels"] {
            q.colorLabels = Set(names.compactMap { $0.string.flatMap(Self.colourLabel)?.rawValue })
        }
        if collection != store.selectedCollectionID { await store.select(collection: collection) }
        if q != store.query { await store.apply(q) }
        while store.images.count < offset + limit, store.hasMore {
            let before = store.images.count
            await store.loadMore()
            if store.images.count == before { break }
        }
        let page = store.images.count > offset ? Array(store.images[offset..<min(offset + limit, store.images.count)]) : []
        return ["source": .string(s.id.uuidString), "collection": collection.map(JSONValue.string) ?? .null,
                "total": .number(Double(store.total)), "offset": .number(Double(offset)), "images": .array(page.map(imageJSON))]
    }

    private func imageJSON(_ i: MacImage) -> JSONValue {
        let state: JSONValue
        switch i.develop?.state {
        case nil: state = .null
        case .developed?: state = "developed"
        case .inQueue?: state = "in_queue"
        case .failed?: state = "failed"
        case .notDeveloped?: state = "not_developed"
        }
        return ["id": .string(Self.idText(i.id)), "file_name": .string(i.fileName), "path": .string(i.url.path),
                "kind": .string(i.kind.rawValue), "rating": .number(Double(i.rating)),
                "color_label": .string(Self.colourName(i.colorLabel)), "captured": i.capturedLocal.map(JSONValue.string) ?? .null,
                "trashed": .bool(i.isTrashed), "offline": .bool(i.isOffline),
                "film": i.develop?.film.map(JSONValue.string) ?? .null, "paper": i.develop?.paper.map(JSONValue.string) ?? .null,
                "developed": state]
    }

    /// `<source>/<image>`, and `#<variant>` after it for a cell of an image with more than one (PRD-G: a cell is a
    /// variant); an id without one names the image's first variant, as every id did before.
    static func idText(_ id: MacImage.ID) -> String { id.source.uuidString + "/" + id.image + (id.variant.map { "#" + $0 } ?? "") }

    static func colourLabel(_ name: String) -> MacColorLabel? {
        guard let i = AgentTools.colourNames.firstIndex(of: name) else { return nil }
        return MacColorLabel(rawValue: i)
    }

    static func colourName(_ label: MacColorLabel?) -> String { AgentTools.colourNames[label?.rawValue ?? 0] }

    /// Each id as a picture of the library — the loaded row, else the helper's own record — or the refusal
    /// that names the first one that is not.
    private func pictures(_ raw: [String]) async throws -> [MacImage] {
        var out: [MacImage] = []
        var seen = Set<MacImage.ID>()
        for text in raw {
            let id = try imageID(text)
            guard seen.insert(id).inserted else { continue }
            if let row = store.images.first(where: { $0.id == id }) { out.append(row); continue }
            do { out.append(try await store.detail(of: id).image) } catch {
                if let e = error as? LibraryError, e.code == .notFound || e.code == .invalidParams {
                    throw AgentError.refused("No picture \(text) in that source.")
                }
                throw Self.classify(error)
            }
        }
        return out
    }

    private func imageID(_ text: String) throws -> MacImage.ID {
        if let slash = text.firstIndex(of: "/") {
            let s = try source(String(text[..<slash]))
            let (image, variant) = Self.splitVariant(String(text[text.index(after: slash)...]))
            guard !image.isEmpty else { throw AgentError.refused("\(text) names no picture.") }
            return MacImage.ID(source: s.id, image: image, variant: variant)
        }
        let (image, variant) = Self.splitVariant(text)
        return MacImage.ID(source: try source(nil).id, image: image, variant: variant)
    }

    /// `<image>#<variant>` as its two parts (`idText`).
    private static func splitVariant(_ text: String) -> (String, String?) {
        guard let hash = text.firstIndex(of: "#") else { return (text, nil) }
        let variant = String(text[text.index(after: hash)...])
        return (String(text[..<hash]), variant.isEmpty ? nil : variant)
    }

    private func imageArgs(_ a: [String: JSONValue], _ key: String = "images") -> [String] {
        if case .array(let items)? = a[key] { return items.compactMap(\.string) }
        return a[key]?.string.map { [$0] } ?? []
    }

    /// The pictures by source, in the order first named.
    private func bySource(_ pictures: [MacImage]) -> [(source: MacSource, images: [MacImage])] {
        var order: [MacSource.ID] = []
        var groups: [MacSource.ID: [MacImage]] = [:]
        for p in pictures {
            if groups[p.id.source] == nil { order.append(p.id.source) }
            groups[p.id.source, default: []].append(p)
        }
        return order.compactMap { id in store.sources.first { $0.id == id }.map { ($0, groups[id]!) } }
    }

    // MARK: - import, trash, rating, label

    private func importImages(_ a: [String: JSONValue]) async throws -> JSONValue {
        let s = try source(a["source"]?.string)
        let mode = a["mode"]?.string.flatMap(MacImportMode.init(rawValue:))
        guard s.acceptsImports else {
            throw AgentError.refused(s.isReadOnly ? MacLibraryError.readOnly.localizedDescription : "\(s.name) takes no imports: import into a SpektraLab catalog or session.")
        }
        let fm = FileManager.default
        var urls: [URL] = []
        for path in imageArgs(a, "paths") {
            let url = try Self.absolute(path, "paths")
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { throw AgentError.refused("Nothing is at \(url.path).") }
            if isDir.boolValue {
                // A folder's own files, one level, as the import page lists a folder dropped on it.
                let inside = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
                urls += inside.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            } else {
                urls.append(url)
            }
        }
        guard !urls.isEmpty else { throw AgentError.refused("Those folders hold no files.") }
        let added = try await store.importFiles(urls, into: s.id, mode: mode)
        return ["source": .string(s.id.uuidString), "asked": .number(Double(urls.count)), "added": .number(Double(added)),
                "mode": .string((mode ?? s.defaultImport).rawValue)]
    }

    private func trash(_ a: [String: JSONValue], _ trashed: Bool) async throws -> JSONValue {
        let groups = bySource(try await pictures(imageArgs(a)))
        for g in groups where g.source.kind == .captureOneCatalog || g.source.kind == .captureOneSession || !g.source.isHelperBacked {
            throw AgentError.refused("\(g.source.name) is Capture One's, read one way: it has no Trash of SpektraLab's.")
        }
        var count = 0
        for g in groups {
            try await store.setTrashed(trashed, for: g.images.map(\.id))
            count += g.images.count
        }
        return [trashed ? "trashed" : "restored": .number(Double(count))]
    }

    private func setRating(_ a: [String: JSONValue]) async throws -> JSONValue {
        let rating = a["rating"]?.number.map { Int($0) }
        let groups = bySource(try await pictures(imageArgs(a)))
        for g in groups {
            // null hands a Capture One row back to Capture One's own value; anywhere else there is none to hand back to.
            let r = rating ?? (g.source.kind == .captureOneCatalog ? nil : 0)
            try await store.setRating(r, for: g.images.map(\.id))
        }
        return ["rated": .number(Double(groups.reduce(0) { $0 + $1.images.count })), "rating": rating.map { .number(Double($0)) } ?? .null]
    }

    private func setColorLabel(_ a: [String: JSONValue]) async throws -> JSONValue {
        let label = a["color"]?.string.flatMap(Self.colourLabel)
        let groups = bySource(try await pictures(imageArgs(a)))
        for g in groups {
            let l = label ?? (g.source.kind == .captureOneCatalog ? nil : .unlabelled)
            try await store.setColorLabel(l, for: g.images.map(\.id))
        }
        return ["labelled": .number(Double(groups.reduce(0) { $0 + $1.images.count })),
                "color": label.map { .string(Self.colourName($0)) } ?? .null]
    }

    // MARK: - export

    private func listRecipes() -> JSONValue {
        ["recipes": .array(model.recipes.recipes.map { r in
            ["name": .string(r.name), "format": .string(r.format.rawValue), "colour": .string(r.colour.rawValue),
             "size": .string(r.size.title), "quality": .number(Double(r.quality))]
        })]
    }

    private func export(_ a: [String: JSONValue]) async throws -> JSONValue {
        let all = model.recipes.recipes
        var recipe: ExportRecipe
        if let name = a["recipe"]?.string {
            guard let r = all.first(where: { $0.name == name }) ?? all.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw AgentError.refused("No recipe named \(name). The recipes: " + all.map(\.name).joined(separator: ", ") + ".")
            }
            recipe = r
        } else {
            guard let first = all.first else { throw AgentError.failed("There are no export recipes.") }
            recipe = first
        }
        // A recipe's size as Export opens it (a preview-size one at 12 MP), into the folder named: never Share.
        recipe = ExportRecipe.opening(recipe)
        recipe.destination = .files
        let folder = try Self.absolute(a["folder"]!.string!, "folder")
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: folder.path, isDirectory: &isDir) {
            guard isDir.boolValue else { throw AgentError.refused("\(folder.path) is a file, not a folder.") }
        }
        let chosen = try await pictures(imageArgs(a))
        if !fm.fileExists(atPath: folder.path) {
            do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
                throw AgentError.failed("The folder could not be made: \(error.localizedDescription)")
            }
        }
        // Each picture's frame, made where it has none (read in place, as the Export page makes them).
        var frameOf: [MacImage.ID: LibraryFrame.ID] = [:]
        var why: [MacImage.ID: String] = [:]
        for g in bySource(chosen) {
            let loaded = Set(store.images.map(\.id))
            let rows = g.images.filter { loaded.contains($0.id) }
            if !rows.isEmpty { frameOf.merge(try await store.frames(for: rows.map(\.id), focus: nil).frames) { a, _ in a } }
            for p in g.images where frameOf[p.id] == nil {
                do { frameOf.merge(try await store.frames(for: [p.id], focus: p.id).frames) { a, _ in a } } catch {
                    why[p.id] = Self.classify(error).description
                }
            }
        }
        var frames: [LibraryFrame.ID] = []
        var imageOf: [LibraryFrame.ID: MacImage] = [:]
        var leftOut: [MacImage] = []
        for p in chosen {
            if let f = frameOf[p.id], imageOf[f] == nil { frames.append(f); imageOf[f] = p } else if frameOf[p.id] == nil { leftOut.append(p) }
        }
        let run = MacExportRun.shared
        guard !frames.isEmpty else {
            throw AgentError.failed("None of the pictures could be made a frame: " + leftOut.map { "\($0.fileName) (\(why[$0.id] ?? "unreadable"))" }.joined(separator: ", "))
        }
        guard run.start(frames, leftOut: leftOut.map { .init(name: $0.fileName, why: why[$0.id] ?? "This picture cannot be opened") },
                        recipe: recipe, folder: folder, exporter: model.exporter) else {
            throw AgentError.failed("The export could not begin.")
        }
        while run.isRunning { try? await Task.sleep(for: .milliseconds(250)) }
        var rows: [JSONValue] = []
        var saved = 0
        // The batch's lines first, then one for each picture left out, in the order given (`MacExportRun.start`).
        let batchLines = run.lines.filter { $0.frameID != nil }.count
        for line in run.lines {
            let image = line.frameID.map { imageOf[$0] } ?? leftOut[safe: line.id - batchLines]
            var row: [String: JSONValue] = ["image": image.map { .string(Self.idText($0.id)) } ?? .null, "name": .string(line.name)]
            switch line.state {
            case .saved(let url): row["state"] = "saved"; row["file"] = .string(url.path); saved += 1
            case .failed(let w): row["state"] = "failed"; row["problem"] = .string(w)
            case .leftOut(let w): row["state"] = "left_out"; row["problem"] = .string(w)
            case .stopped: row["state"] = "stopped"
            case .waiting, .running: row["state"] = "unfinished"
            }
            rows.append(.object(row))
        }
        // The batch is over and read: the Export page opens on none of it.
        run.reset()
        return ["recipe": .string(recipe.name), "folder": .string(folder.path), "saved": .number(Double(saved)),
                "pictures": .array(rows)]
    }

    // MARK: - develop

    private func listStocks() -> JSONValue {
        let catalog = StockCatalog.shared
        func row(_ s: Stock) -> JSONValue {
            ["id": .string(s.id), "name": .string(s.name), "kind": .string(s.kind), "positive": .bool(s.isPositive),
             "monochrome": .bool(s.isMonochrome)]
        }
        return ["films": .array(catalog.films.map(row)), "papers": .array(catalog.papers.map(row)),
                "digital_intermediate": [
                    "id": .string(StockPreviewCard.digitalIntermediate),
                    "about": "Instead of a paper: the negative scanned as a Digital Intermediate. Colour negative films only; set_develop's digital_intermediate.",
                ]]
    }

    private func listLUTs() async -> JSONValue {
        let library = LUTLibrary.shared
        if !library.loaded { await library.load() }
        return ["luts": .array(library.assets.map { a in
            ["id": .string(a.id), "name": .string(a.name), "size": .number(Double(a.size)),
             "encoding": .string(a.encoding.rawValue), "present": .bool(library.present.contains(a.id))]
        })]
    }

    /// The frame a picture's develop is kept in, if it has one (nothing is made).
    private func frameID(of p: MacImage) -> LibraryFrame.ID? {
        guard let id = p.develop?.frameID, model.library.frame(id) != nil else { return nil }
        return id
    }

    /// The picture's frame, made now if it has none. Refuses half-frame pairs unless `allowPair` is true.
    private func ensuredFrame(for p: MacImage, allowPair: Bool = false) async throws -> (LibraryFrame.ID, LibraryFrame) {
        if !allowPair, p.kind == .pair {
            throw AgentError.refused("\(p.fileName) is a half-frame pair: change it on its Develop page.")
        }
        let id: LibraryFrame.ID
        if let existing = frameID(of: p) { id = existing } else {
            guard let made = try await store.frames(for: [p.id], focus: p.id).frames[p.id] else {
                throw AgentError.failed("\(p.fileName) could not be made a frame.")
            }
            id = made
        }
        guard let f = model.library.frame(id) else {
            throw AgentError.failed("\(p.fileName) could not be opened as a frame.")
        }
        if !allowPair, f.isPair {
            throw AgentError.refused("\(p.fileName) is a half-frame pair: change it on its Develop page.")
        }
        return (id, f)
    }

    /// The picture's pixel dimensions (original, falling back to preview).
    private static func pixelSize(of f: LibraryFrame) -> PixelSize? {
        if f.originalSize.width > 0 && f.originalSize.height > 0 { return f.originalSize }
        if f.previewSize.width > 0 && f.previewSize.height > 0 { return f.previewSize }
        return nil
    }

    /// Applies an edit via the app's own history/session path and returns the updated develop JSON.
    private func commitEdit(for p: MacImage, frame id: LibraryFrame.ID, _ mutate: (inout FrameEdit) -> Void) -> JSONValue {
        model.change(id, as: .elsewhere, .agent, mutate)
        store.refreshDevelopInfo()
        let row = store.images.first { $0.id == p.id } ?? p
        return developJSON(row, frame: id)
    }

    /// The edit as it stands: on its develop page when one is open, in the library otherwise.
    private func edit(_ id: LibraryFrame.ID) -> FrameEdit? { model.openSession(id)?.edit ?? model.library.frame(id)?.edit }

    private func getDevelop(_ a: [String: JSONValue]) async throws -> JSONValue {
        let p = try await pictures([a["image"]!.string!])[0]
        return developJSON(p, frame: frameID(of: p))
    }

    private func developJSON(_ p: MacImage, frame id: LibraryFrame.ID?) -> JSONValue {
        let catalog = StockCatalog.shared
        guard let id, let e = edit(id), let f = model.library.frame(id) else {
            let pair = model.settings.newFrameStocks
            return ["image": .string(Self.idText(p.id)), "has_frame": false,
                    "note": "Not opened in SpektraLab yet: a new frame starts with this film and paper.",
                    "film": .string(pair.film), "film_name": catalog.stock(pair.film).map { .string($0.name) } ?? .null,
                    "paper": .string(pair.paper), "paper_name": catalog.stock(pair.paper).map { .string($0.name) } ?? .null]
        }
        let params = e.params
        let scanned = catalog.isScanned(params)
        let di = params.digitalIntermediate && !params.scanFilm
        let state: String
        switch CatalogSourcesStore.developInfo(f).state {
        case .developed: state = "developed"
        case .inQueue: state = "in_queue"
        case .failed: state = "failed"
        case .notDeveloped: state = "not_developed"
        }
        let developDetail: JSONValue = [
            "auto_exposure": .bool(params.autoExposure),
            "auto_exposure_method": params.autoExposureMethod.map(JSONValue.string) ?? .null,
            "film_frame": .string(params.filmFrame),
            "film_side": .string(params.filmSide),
            "side_length_mm": .number(params.sideLengthMM),
            "film_format_mm": .number(params.filmFormatMM),
            "grain_active": .bool(params.grainActive),
            "grain_amount": .number(params.effects.grain),
            "grain_softness_um": .number(params.effects.grainSoftnessUM),
            "grain_layered": .bool(params.effects.grainLayered),
            "halation_active": .bool(params.halationActive),
            "halation_amount": .number(params.effects.halation),
            "scatter_amount": .number(params.effects.scatter),
            "antihalation_removed": .bool(params.antihalationRemoved),
            "couplers_active": .bool(params.effects.couplersActive),
            "couplers_amount": .number(params.effects.couplers),
            "glare_active": .bool(params.glareActive),
            "glare_amount": .number(params.effects.glare),
            "print_brightness_stops": .number(params.printBrightnessStops),
            "y_filter_shift": .number(params.yFilterShift),
            "m_filter_shift": .number(params.mFilterShift),
            "preflash_exposure": .number(params.preflashExposure),
            "print_effects": .bool(params.printEffects),
            "edr": .bool(params.extendedDynamicRange),
            "hdr": .bool(e.hdr),
            "hdr_peak_stops": .number(e.hdrPeak),
        ]
        return ["image": .string(Self.idText(p.id)), "has_frame": true,
                "film": .string(params.filmStock), "film_name": catalog.stock(params.filmStock).map { .string($0.name) } ?? .null,
                "paper": scanned || di ? .null : .string(params.printStock),
                "paper_name": scanned || di ? .null : catalog.stock(params.printStock).map { .string($0.name) } ?? .null,
                "scanned": .bool(scanned && !di), "digital_intermediate": .bool(di),
                "film_exposure_ev": .number(params.exposureCompensationEV),
                "applies_film": .bool(f.filmed(e).appliesFilm), "pair": .string(catalog.pairText(params)),
                "developed": .string(state), "open_in_develop": .bool(model.openSession(id) != nil),
                "decode": Self.decodeJSON(e.decode, sceneCurve: e.params.sceneCurve),
                "develop": developDetail,
                "adjustments": Self.adjustmentsJSON(e.adjustments),
                "geometry": Self.geometryJSON(e.geometry),
                "film_framing": e.filmEdge.framing.map(Self.geometryJSON) ?? .null,
                "print_crop": Self.geometryJSON(e.printCrop)]
    }

    private static func decodeJSON(_ d: DecodeSettings, sceneCurve: CurveSet) -> JSONValue {
        [
            "white_balance": .string(d.whiteBalance.rawValue),
            "temperature": .number(d.temperature),
            "tint": .number(d.tint),
            "temperature_as_shot": .bool(d.temperatureAsShot),
            "tint_as_shot": .bool(d.tintAsShot),
            "lens_correction": .bool(d.lensCorrection),
            "lens_distortion": .number(d.lensDistortion),
            "lens_light_falloff": .number(d.lensLightFalloff),
            "lens_hide_distorted_areas": .bool(d.lensHideDistortedAreas),
            "lens_chromatic_aberration": .bool(d.lensChromaticAberration),
            "scene_curve": curvesJSON(sceneCurve),
        ]
    }

    private static func curvesJSON(_ curves: CurveSet) -> JSONValue {
        var obj: [String: JSONValue] = [:]
        for ch in CurveChannel.allCases {
            let pts: [JSONValue] = curves[ch].points.map { ["x": .number(Double($0.x)), "y": .number(Double($0.y))] }
            let pc = curves.parametric[ch]
            obj[ch.rawValue] = [
                "points": .array(pts),
                "parametric": [
                    "highlights": .number(pc.highlights), "lights": .number(pc.lights),
                    "darks": .number(pc.darks), "shadows": .number(pc.shadows),
                    "shadow_split": .number(pc.shadowSplit), "midtone_split": .number(pc.midtoneSplit),
                    "highlight_split": .number(pc.highlightSplit),
                ],
            ]
        }
        return .object(obj)
    }

    private static func parseCurves(_ value: JSONValue?, base: CurveSet, path: String) throws
        -> [(CurveChannel, [CGPoint]?, [String: JSONValue]?)] {
        guard case .object(let curvesObj)? = value else { return [] }
        var out: [(CurveChannel, [CGPoint]?, [String: JSONValue]?)] = []
        for (chName, chVal) in curvesObj.sorted(by: { $0.key < $1.key }) {
            guard let ch = CurveChannel(rawValue: chName), let spec = chVal.object else {
                throw AgentError.refused("\(path): unknown curve channel \(chName).")
            }
            var pts: [CGPoint]? = nil
            if case .array(let rawPts)? = spec["points"] {
                let sorted = rawPts.compactMap { v -> CGPoint? in
                    guard let x = v["x"]?.number, let y = v["y"]?.number else { return nil }
                    return CGPoint(x: x, y: y)
                }.sorted { $0.x < $1.x }
                for i in 1..<sorted.count where sorted[i].x - sorted[i - 1].x < 1e-3 {
                    throw AgentError.refused("\(path).\(chName).points must have distinct x values (gap >= 0.001).")
                }
                pts = sorted
            }
            let para = spec["parametric"]?.object
            if let para {
                let current = base.parametric[ch]
                let s0 = para["shadow_split"]?.number ?? current.shadowSplit
                let s1 = para["midtone_split"]?.number ?? current.midtoneSplit
                let s2 = para["highlight_split"]?.number ?? current.highlightSplit
                let g = ParametricCurve.splitGap
                guard s0 >= g, s1 - s0 >= g, s2 - s1 >= g, s2 <= 1 - g else {
                    throw AgentError.refused("\(path).\(chName).parametric splits must stay ordered with gap >= \(g).")
                }
            }
            out.append((ch, pts, para))
        }
        return out
    }

    private static func applyCurves(_ parsed: [(CurveChannel, [CGPoint]?, [String: JSONValue]?)], to curves: inout CurveSet) {
        for (ch, pts, para) in parsed {
            if let pts { curves[ch] = Curve(points: pts) }
            if let para {
                var pc = curves.parametric[ch]
                if let v = para["highlights"]?.number { pc[.highlights] = v }
                if let v = para["lights"]?.number { pc[.lights] = v }
                if let v = para["darks"]?.number { pc[.darks] = v }
                if let v = para["shadows"]?.number { pc[.shadows] = v }
                if let v = para["shadow_split"]?.number { pc.shadowSplit = v }
                if let v = para["midtone_split"]?.number { pc.midtoneSplit = v }
                if let v = para["highlight_split"]?.number { pc.highlightSplit = v }
                curves.parametric[ch] = pc
            }
        }
    }

    private static func adjustmentsJSON(_ adj: Adjustments) -> JSONValue {
        func zoneJSON(_ z: ColorZone) -> JSONValue {
            ["hue": .number(z.hue), "saturation": .number(z.saturation), "luminance": .number(z.luminance)]
        }
        func bandJSON(_ b: HSLBand) -> JSONValue {
            ["hue": .number(b.hue), "saturation": .number(b.saturation), "luminance": .number(b.luminance)]
        }
        func rowJSON(_ r: MixerRow) -> JSONValue {
            ["red": .number(r.red), "green": .number(r.green), "blue": .number(r.blue)]
        }
        var hslObj: [String: JSONValue] = [:]
        for h in HSLHue.allCases { hslObj[h.rawValue] = bandJSON(adj.hsl[h]) }
        let lutJSON: JSONValue = adj.lut.map {
            ["id": .string($0.id), "name": .string($0.name), "on": .bool($0.on), "intensity": .number($0.intensity)]
        } ?? .null
        return [
            "enabled": .bool(adj.enabled),
            "temperature": .number(adj.temperature),
            "tint": .number(adj.tint),
            "exposure": .number(adj.exposure),
            "contrast": .number(adj.contrast),
            "brightness": .number(adj.brightness),
            "highlights": .number(adj.highlights),
            "shadows": .number(adj.shadows),
            "whites": .number(adj.whites),
            "blacks": .number(adj.blacks == 0 ? 0 : adj.blacks),
            "saturation": .number(adj.saturation),
            "vibrance": .number(adj.vibrance),
            "vignette": ["amount": .number(adj.vignette.amount), "midpoint": .number(adj.vignette.midpoint)],
            "curves": curvesJSON(adj.curves),
            "color_balance": [
                "master": zoneJSON(adj.colorBalance.master),
                "shadows": zoneJSON(adj.colorBalance.shadows),
                "midtones": zoneJSON(adj.colorBalance.midtones),
                "highlights": zoneJSON(adj.colorBalance.highlights),
            ],
            "hsl": .object(hslObj),
            "channel_mixer": [
                "red": rowJSON(adj.channelMixer.red),
                "green": rowJSON(adj.channelMixer.green),
                "blue": rowJSON(adj.channelMixer.blue),
            ],
            "lut": lutJSON,
        ]
    }

    private static func geometryJSON(_ g: Geometry) -> JSONValue {
        [
            "crop": ["x": .number(g.crop.x), "y": .number(g.crop.y), "width": .number(g.crop.width), "height": .number(g.crop.height)],
            "aspect": .string(g.aspect.rawValue),
            "angle": .number(g.angle),
            "quarter_turns": .number(Double(((g.quarterTurns % 4) + 4) % 4)),
            "flip_h": .bool(g.flipH),
            "flip_v": .bool(g.flipV),
            "vertical": .number(g.vertical),
            "horizontal": .number(g.horizontal),
        ]
    }

    /// `set_decode`'s settings that only a RAW's decode has.
    private static let rawDecodeFields = ["white_balance", "temperature", "tint", "tint_as_shot", "lens_correction", "lens_distortion",
                                          "lens_light_falloff", "lens_hide_distorted_areas", "lens_chromatic_aberration"]

    private func setDecode(_ a: [String: JSONValue]) async throws -> JSONValue {
        guard a.keys.contains(where: { $0 != "image" }) else {
            throw AgentError.refused("set_decode needs at least one setting besides image.")
        }
        let wb = a["white_balance"]?.string.flatMap(DecodeSettings.WhiteBalance.init(rawValue:))
        if let wb, wb != .custom, a["temperature"] != nil {
            throw AgentError.refused("set_decode: pass white_balance \"\(wb.rawValue)\" or temperature, not both.")
        }
        if a["tint_as_shot"]?.bool == true, a["tint"] != nil {
            throw AgentError.refused("set_decode: pass tint_as_shot true or tint, not both.")
        }
        let p = try await pictures([a["image"]!.string!])[0]
        if p.kind == .pair { throw AgentError.refused("\(p.fileName) is a half-frame pair: change it on its Develop page.") }
        // The white balance and the lens correction reach a RAW's own decode and nothing else (`ScenePanel.reach`,
        // `LensCorrectionPart`): on another picture their controls stand down, so the call is refused, not ignored.
        if let named = Self.rawDecodeFields.first(where: { a[$0] != nil }) {
            let readsRAW = frameID(of: p).flatMap { model.library.frame($0)?.developsFromRAW } ?? (p.kind == .raw)
            guard readsRAW else {
                throw AgentError.refused("set_decode: \(named) is for a RAW picture developed from its original, and \(p.fileName) is not one. scene_curve works on any picture.")
            }
        }
        let reset = a["reset"]?.bool == true
        let baseCurve = reset ? CurveSet() : (frameID(of: p).flatMap { edit($0)?.params.sceneCurve } ?? CurveSet())
        let parsedCurve = try Self.parseCurves(a["scene_curve"], base: baseCurve, path: "set_decode: scene_curve")

        let (id, _) = try await ensuredFrame(for: p)
        return commitEdit(for: p, frame: id) { e in
            if reset {
                e.decode.setAsShot()
                e.params.sceneCurve = CurveSet()
            }
            if let wb {
                e.decode.setTemperatureMode(wb)
                if let kelvin = wb.kelvin, a["temperature"] == nil { e.decode.temperature = kelvin }
            }
            if let temp = a["temperature"]?.number { e.decode.setTemperature(temp) }
            if let tint = a["tint"]?.number { e.decode.setTint(tint) }
            if let tintAsShot = a["tint_as_shot"]?.bool { e.decode.tintAsShot = tintAsShot }
            if let v = a["lens_correction"]?.bool { e.decode.lensCorrection = v }
            if let v = a["lens_distortion"]?.number { e.decode.lensDistortion = v }
            if let v = a["lens_light_falloff"]?.number { e.decode.lensLightFalloff = v }
            if let v = a["lens_hide_distorted_areas"]?.bool { e.decode.lensHideDistortedAreas = v }
            if let v = a["lens_chromatic_aberration"]?.bool { e.decode.lensChromaticAberration = v }
            Self.applyCurves(parsedCurve, to: &e.params.sceneCurve)
        }
    }

    private func setDevelop(_ a: [String: JSONValue]) async throws -> JSONValue {
        guard a.keys.contains(where: { $0 != "image" }) else {
            throw AgentError.refused("set_develop needs at least one setting besides image.")
        }
        let film = a["film"]?.string, paper = a["paper"]?.string
        let di = a["digital_intermediate"]?.bool, ev = a["film_exposure_ev"]?.number
        let filmFrameArg = a["film_frame"]?.string
        let filmSideArg = a["film_side"]?.string.flatMap(FilmSide.init(rawValue:))
        let sideLengthArg = a["side_length_mm"]?.number
        let aeMethodArg = a["auto_exposure_method"]?.string
        let catalog = StockCatalog.shared
        if let film, catalog.stock(film)?.isFilm != true { throw AgentError.refused("No film \(film): list_stocks gives their ids.") }
        if let paper, catalog.stock(paper)?.isPaper != true {
            throw AgentError.refused(paper == StockPreviewCard.digitalIntermediate
                ? "The Digital Intermediate is not a paper: set digital_intermediate to true." : "No paper \(paper): list_stocks gives their ids.")
        }
        if paper != nil, di == true { throw AgentError.refused("Choose a paper or the Digital Intermediate, not both.") }
        let p = try await pictures([a["image"]!.string!])[0]
        if p.kind == .pair { throw AgentError.refused("\(p.fileName) is a half-frame pair: change it on its Develop page.") }
        // A double is always the film's: the switch is not on its page, and would do nothing.
        if a["applies_film"]?.bool == false, frameID(of: p).flatMap({ model.library.frame($0) })?.isDouble == true {
            throw AgentError.refused("\(p.fileName) is a double exposure: it is always developed through its film, so applies_film cannot be false.")
        }
        let existingEdit = frameID(of: p).flatMap { edit($0) }
        // The film the rules are held to: the one asked for, else the frame's, else a new frame's.
        let held = film ?? existingEdit?.params.filmStock ?? model.settings.newFrameStocks.film
        let heldName = catalog.stock(held)?.name ?? held
        if let paper {
            if catalog.isSlide(held) { throw AgentError.refused("\(heldName) is a slide film: it is scanned, never printed.") }
            if let why = catalog.whyNotPrinted(film: held, on: paper) {
                throw AgentError.refused("\(catalog.stock(paper)?.name ?? paper) cannot print \(heldName): it is \(why).")
            }
        }
        if di == true, !StockPreviewRules.takesDigitalIntermediate(held, catalog) {
            throw AgentError.refused("The Digital Intermediate is for a colour negative film, and \(heldName) is not one.")
        }
        let offeredFrames = FilmFrame.offered(stockID: held) + [FilmFrame.custom]
        let chosenFrame: FilmFrame?
        if let filmFrameArg {
            guard let found = offeredFrames.first(where: { $0.id == filmFrameArg }) else {
                throw AgentError.refused("No film_frame \(filmFrameArg) for \(heldName). Offered: " + offeredFrames.map(\.id).joined(separator: ", ") + ".")
            }
            chosenFrame = found
        } else {
            chosenFrame = nil
        }
        if let chosenFrame, chosenFrame.id != FilmFrame.custom.id, sideLengthArg != nil {
            throw AgentError.refused("set_develop: side_length_mm is only for film_frame \"Custom\" (omit film_frame or pass \"Custom\").")
        }
        if filmSideArg != nil, chosenFrame == nil, sideLengthArg == nil, existingEdit?.params.filmFrame != FilmFrame.custom.id {
            throw AgentError.refused("set_develop: film_side alone requires an existing Custom frame; pass film_frame or side_length_mm.")
        }
        // Everything checked: the frame (made now where the picture has none, read in place), then the change.
        let (id, f) = try await ensuredFrame(for: p)
        let photo = Self.pixelSize(of: f) ?? PixelSize(width: 3, height: 2)
        // As Develop's strips and sliders change them: a film is loaded, a paper printed on,
        // never `filmStock` or `printStock` set alone (PAGES.md §4 rules 8–9).
        // An agent's change is the person's through the agent: one step of the frame's history (PRD-F §3.3).
        return commitEdit(for: p, frame: id) { e in
            if let film { e.params.load(film: film) }
            if let paper { e.params.print(on: paper) }
            if di == true { e.params.scanFilm = false; e.params.digitalIntermediate = true }
            if di == false, e.params.digitalIntermediate { e.params.print(on: e.params.printStock) }
            if let ev { e.params.exposureCompensationEV = ev }
            if let appliesFilm = a["applies_film"]?.bool { e.setAppliesFilm(appliesFilm) }
            if let ae = a["auto_exposure"]?.bool { e.params.autoExposure = ae }
            if let aeMethodArg { e.params.autoExposureMethod = aeMethodArg }
            if let chosenFrame, chosenFrame.id != FilmFrame.custom.id {
                if let filmSideArg { e.params.filmSide = filmSideArg.rawValue }
                e.params.take(size: chosenFrame, photo: photo)
            } else if chosenFrame != nil || filmSideArg != nil || sideLengthArg != nil {
                let side = filmSideArg ?? FilmSide(rawValue: e.params.filmSide) ?? .short
                e.params.take(customSide: side, lengthMM: sideLengthArg ?? e.params.sideLengthMM, photo: photo)
            }
            if let v = a["grain_active"]?.bool { e.params.grainActive = v }
            if let v = a["grain_amount"]?.number { e.params.effects.grain = v }
            if let v = a["grain_softness_um"]?.number { e.params.effects.grainSoftnessUM = v }
            if let v = a["grain_layered"]?.bool { e.params.effects.grainLayered = v }
            if let v = a["halation_active"]?.bool { e.params.halationActive = v }
            if let v = a["halation_amount"]?.number { e.params.effects.halation = v }
            if let v = a["scatter_amount"]?.number { e.params.effects.scatter = v }
            if let v = a["antihalation_removed"]?.bool { e.params.antihalationRemoved = v }
            if let v = a["couplers_active"]?.bool { e.params.effects.couplersActive = v }
            if let v = a["couplers_amount"]?.number { e.params.effects.couplers = v }
            if let v = a["glare_active"]?.bool { e.params.glareActive = v }
            if let v = a["glare_amount"]?.number { e.params.effects.glare = v }
            if let v = a["print_brightness_stops"]?.number { e.params.printBrightnessStops = v }
            if let v = a["y_filter_shift"]?.number { e.params.yFilterShift = v }
            if let v = a["m_filter_shift"]?.number { e.params.mFilterShift = v }
            if let v = a["preflash_exposure"]?.number { e.params.preflashExposure = v }
            if let v = a["print_effects"]?.bool { e.params.printEffects = v }
            if let v = a["edr"]?.bool { e.params.edrChoice = v }
            if let v = a["hdr"]?.bool { e.hdr = v }
            if let v = a["hdr_peak_stops"]?.number { e.hdrPeak = v }
        }
    }

    private func setEdit(_ a: [String: JSONValue]) async throws -> JSONValue {
        guard a.keys.contains(where: { $0 != "image" }) else {
            throw AgentError.refused("set_edit needs at least one adjustment besides image.")
        }
        let p = try await pictures([a["image"]!.string!])[0]
        if p.kind == .pair { throw AgentError.refused("\(p.fileName) is a half-frame pair: change it on its Develop page.") }
        let reset = a["reset"]?.bool == true
        let baseAdj = reset ? Adjustments() : (frameID(of: p).flatMap { edit($0)?.adjustments } ?? Adjustments())

        // Validate curve points and parametric split ordering before mutating or creating a frame.
        let parsedCurves = try Self.parseCurves(a["curves"], base: baseAdj.curves, path: "set_edit: curves")

        // Validate LUT reference before mutating or creating a frame.
        var lutUpdate: (set: Bool, ref: LUTReference?) = (false, nil)
        if let lutVal = a["lut"] {
            if lutVal == .null {
                lutUpdate = (true, nil)
            } else if let obj = lutVal.object, let lutID = obj["id"]?.string {
                let library = LUTLibrary.shared
                if !library.loaded { await library.load() }
                guard let asset = library.assets.first(where: { $0.id == lutID }) else {
                    throw AgentError.refused("No LUT \(lutID): list_luts gives their ids.")
                }
                let prev = baseAdj.lut?.id == lutID ? baseAdj.lut : nil
                let on = obj["on"]?.bool ?? prev?.on ?? true
                let intensity = obj["intensity"]?.number ?? prev?.intensity ?? 100
                lutUpdate = (true, LUTReference(id: asset.id, name: asset.name, on: on, intensity: intensity))
            }
        }

        let (id, _) = try await ensuredFrame(for: p)
        return commitEdit(for: p, frame: id) { e in
            var adj = reset ? Adjustments() : e.adjustments
            if let v = a["enabled"]?.bool { adj.enabled = v }
            for control in Layer2Control.allCases where control != .vignette && control != .vignetteMidpoint {
                if let v = a[control.rawValue]?.number { adj[control] = v }
            }
            if case .object(let vig)? = a["vignette"] {
                if let v = vig["amount"]?.number { adj[.vignette] = v }
                if let v = vig["midpoint"]?.number { adj[.vignetteMidpoint] = v }
            }
            Self.applyCurves(parsedCurves, to: &adj.curves)
            if case .object(let cb)? = a["color_balance"] {
                for zone in ColorBalance.Zone.allCases {
                    guard case .object(let z)? = cb[zone.rawValue] else { continue }
                    var current = adj.colorBalance[zone]
                    if let v = z["hue"]?.number { current.hue = v }
                    if let v = z["saturation"]?.number { current.saturation = v }
                    if let v = z["luminance"]?.number { current.luminance = v }
                    adj.colorBalance[zone] = current
                }
            }
            if case .object(let hsl)? = a["hsl"] {
                for hue in HSLHue.allCases {
                    guard case .object(let b)? = hsl[hue.rawValue] else { continue }
                    var band = adj.hsl[hue]
                    if let v = b["hue"]?.number { band[.hue] = v }
                    if let v = b["saturation"]?.number { band[.saturation] = v }
                    if let v = b["luminance"]?.number { band[.luminance] = v }
                    adj.hsl[hue] = band
                }
            }
            if case .object(let mixer)? = a["channel_mixer"] {
                for outCh in ChannelMixer.Channel.allCases {
                    guard case .object(let row)? = mixer[outCh.rawValue] else { continue }
                    var current = adj.channelMixer[outCh]
                    if let v = row["red"]?.number { current[.red] = v }
                    if let v = row["green"]?.number { current[.green] = v }
                    if let v = row["blue"]?.number { current[.blue] = v }
                    adj.channelMixer[outCh] = current
                }
            }
            if lutUpdate.set { adj.lut = lutUpdate.ref }
            e.adjustments = adj
        }
    }

    private func setGeometry(_ a: [String: JSONValue]) async throws -> JSONValue {
        guard a.keys.contains(where: { $0 != "image" && $0 != "target" }) else {
            throw AgentError.refused("set_geometry needs at least one setting besides image and target.")
        }
        let isDevelop = a["target"]?.string == "develop"
        let changesPerspective = a["vertical"] != nil || a["horizontal"] != nil
        let perspectiveRefusal = AgentError.refused("Perspective (vertical/horizontal) is only supported on RAW pictures with target \"develop\".")
        if changesPerspective, !isDevelop {
            throw perspectiveRefusal
        }
        var cropRect: CropRect? = nil
        if case .object(let c)? = a["crop"],
           let x = c["x"]?.number, let y = c["y"]?.number, let w = c["width"]?.number, let h = c["height"]?.number {
            guard x + w <= 1.000_001, y + h <= 1.000_001 else {
                throw AgentError.refused("set_geometry: crop must lie inside [0, 1] x [0, 1] (x + width <= 1, y + height <= 1).")
            }
            cropRect = CropRect(x: x, y: y, width: w, height: h)
        }
        let aspectArg = a["aspect"]?.string.flatMap(CropAspect.init(rawValue:))
        let p = try await pictures([a["image"]!.string!])[0]
        if changesPerspective, p.kind != .raw { throw perspectiveRefusal }
        // Asked of the frame there is, before one is made: a new frame has no film edge.
        let kept = frameID(of: p)
        if changesPerspective, let kept, model.library.frame(kept)?.isRAW == false { throw perspectiveRefusal }
        if isDevelop, aspectArg != nil, let kept, edit(kept)?.filmEdge.effective == true {
            throw AgentError.refused("set_geometry: a film edge fixes Develop's aspect. Use crop to position the picture under the gate, or target \"print\" to change the finished crop's aspect.")
        }
        let (id, f) = try await ensuredFrame(for: p)
        let current = edit(id) ?? f.edit
        let heldByFilm = isDevelop && current.filmEdge.effective
        let refSize = isDevelop
            ? Self.pixelSize(of: f).map { CGSize(width: $0.width, height: $0.height) } ?? .zero
            : finishedSize(of: f, edit: current)
        let canFit = refSize.width > 0 && refSize.height > 0
        if !canFit, cropRect != nil || aspectArg != nil {
            throw AgentError.refused("set_geometry: the picture's dimensions are not available to fit a crop.")
        }
        let reset = a["reset"]?.bool == true
        return commitEdit(for: p, frame: id) { e in
            var g = reset ? Geometry.default : (isDevelop ? e.geometry : e.printCrop.onFinished(refSize))
            if let turns = a["quarter_turns"]?.number { g.quarterTurns = ((Int(turns) % 4) + 4) % 4 }
            if let v = a["flip_h"]?.bool { g.flipH = v }
            if let v = a["flip_v"]?.bool { g.flipV = v }
            if changesPerspective {
                g = g.perspective(vertical: a["vertical"]?.number ?? g.vertical,
                                  horizontal: a["horizontal"]?.number ?? g.horizontal)
            }
            if !heldByFilm {
                if let aspectArg { g.aspect = aspectArg }
                if let cropRect {
                    g = g.redrawn(as: cropRect, in: refSize)
                } else if aspectArg != nil {
                    g = g.constrained(in: refSize)
                }
            }
            if let angle = a["angle"]?.number {
                if canFit { g = g.straightened(to: angle, in: refSize) } else { g.angle = angle }
            }
            // A crop back at nothing is stored as nothing, as the crop page's Done stores it.
            if g.isIdentity, g.aspect == .free { g = .default }
            if isDevelop {
                e.geometry = g
                if heldByFilm {
                    if reset { e.filmEdge.framing = nil }
                    if let cropRect {
                        e.filmEdge.framing = Self.filmFraming(cropRect, edge: e.filmEdge, photo: g, source: refSize)
                    }
                }
            } else {
                e.printCrop = g
            }
        }
    }

    /// The finished picture's size, its film edge included, as `edit` makes it: the export's own plan of it. Not the
    /// develop there is to show (`DevelopedFrameView.finishedSize`): an agent's calls come faster than develops, and
    /// after a turn or a film edge the one there is may still have the shape before it.
    private func finishedSize(of f: LibraryFrame, edit: FrameEdit) -> CGSize {
        guard Self.pixelSize(of: f) != nil else { return .zero }
        var whole = f
        whole.edit = edit
        whole.edit.printCrop = .default
        let size = model.exporter.outputSize(whole, ExportRecipe(format: .jpeg, size: .full, colour: .sRGB, destination: .share))
        return CGSize(width: size.width, height: size.height)
    }

    private static func filmFraming(_ crop: CropRect, edge: FilmEdgeSettings, photo: Geometry, source: CGSize) -> Geometry {
        var framing = FilmFraming.largest(format: edge.format, turn: edge.turn, source: source, photo: photo)
        let scale = min(crop.width / framing.crop.width, crop.height / framing.crop.height)
        let width = framing.crop.width * scale
        let height = framing.crop.height * scale
        framing.crop = CropRect(x: crop.x + (crop.width - width) / 2, y: crop.y + (crop.height - height) / 2,
                                width: width, height: height)
        framing = framing.fitted(in: source)
        framing.intendedSize = CGSize(width: framing.crop.width, height: framing.crop.height)
        return framing
    }

    private func renderPreview(_ a: [String: JSONValue]) async throws -> JSONValue {
        let p = try await pictures([a["image"]!.string!])[0]
        // Before a frame is made. An export under way was asked of already (`run`).
        if MacBatchDevelop.shared.isRunning {
            throw AgentError.refused("Develop with Defaults is under way in SpektraLab. Try again when it has finished.")
        }
        let (id, _) = try await ensuredFrame(for: p, allowPair: true)
        let maxEdge = Int(a["max_edge"]?.number ?? 1024)
        let includeBase64 = a["include_base64"]?.bool ?? true
        var recipe = ExportRecipe(format: .jpeg, size: .longEdge(maxEdge), colour: .sRGB, destination: .share)
        recipe.quality = Int(a["quality"]?.number ?? 82)
        guard let result = try await model.exporter.withPreview(id, recipe: recipe, read: { item -> JSONValue in
            guard item.state == .done, let file = item.file else {
                let why: String
                switch item.state {
                case .failed(let message), .notSaved(let message): why = message.isEmpty ? "not saved" : message
                case .stopped: why = "stopped"
                default: why = "unfinished"
                }
                throw AgentError.failed("Preview render failed: \(why).")
            }

            var out: [String: JSONValue] = [
                "image": .string(Self.idText(p.id)),
                "mime_type": "image/jpeg",
                "width": .number(Double(item.size.width)),
                "height": .number(Double(item.size.height)),
            ]
            do {
                if includeBase64 {
                    let data = try Data(contentsOf: file)
                    out["bytes"] = .number(Double(data.count))
                    out["image_base64"] = .string(data.base64EncodedString())
                } else {
                    let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    out["bytes"] = .number(Double(bytes))
                }
            } catch {
                throw AgentError.failed("The preview could not be read: \(error.localizedDescription)")
            }
            return .object(out)
        }) else {
            throw AgentError.failed("The preview render could not begin.")
        }
        return result
    }

    // MARK: - small things

    /// An absolute path (a `~` is the home's), or the refusal.
    static func absolute(_ path: String, _ key: String) throws -> URL {
        let p = (path as NSString).expandingTildeInPath
        guard p.hasPrefix("/") else { throw AgentError.refused("\(key) must be an absolute path; got \(path).") }
        return URL(fileURLWithPath: p).standardizedFileURL
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
