// Mac catalog rows refer to the project recipe, never to the disposable guide.
import Foundation

extension CatalogSourcesStore {
    nonisolated static func trichromeFile(_ frame: LibraryFrame) -> URL {
        let name = frame.fileName.replacingOccurrences(of: "/", with: "-")
        return root.appending(path: "Trichromes/\(frame.id.uuidString)", directoryHint: .isDirectory)
            .appendingPathComponent(name + ".spektratrichrome")
    }

    private static var trichromeIndex: URL { root.appending(path: "MacLibrary/trichromes.json") }

    private static func trichromeRows() throws -> PairRecord {
        guard FileManager.default.fileExists(atPath: trichromeIndex.path) else { return PairRecord() }
        return try JSONDecoder().decode(PairRecord.self, from: Data(contentsOf: trichromeIndex))
    }

    private static func recordTrichromes(_ rows: PairRecord) throws {
        try FileManager.default.createDirectory(at: trichromeIndex.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(rows).write(to: trichromeIndex, options: .atomic)
    }

    func placeTrichromes() async {
        guard let model, model.library.persistence != nil else { return }
        for frame in model.library.frames where frame.trichrome != nil {
            await placeTrichrome(frame.id)
        }
    }

    func placeTrichrome(_ id: UUID) async {
        guard let model, model.library.persistence != nil, let frame = model.library.frame(id),
              let project = frame.trichrome, pairPlacing.insert(id).inserted else { return }
        defer { pairPlacing.remove(id) }
        let url = Self.trichromeFile(frame)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let recipe = try encoder.encode(project)
            if (try? Data(contentsOf: url)) != recipe {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try recipe.write(to: url, options: .atomic)
            }
            guard try Self.trichromeRows().placed[id.uuidString] == nil,
                  let (source, handle) = await pairHome(model.library.frame(project[.red].frame)?.picture.fileURL),
                  model.library.frame(id)?.trichrome != nil else { return }
            let item = LibraryClient.AddItem(url: url, capturedLocal: Self.wallClockString(frame.captureDate),
                                             width: frame.originalSize.width, height: frame.originalSize.height, cameraModel: frame.camera)
            let result = try await client.add(handle, [item], copy: false, recentImport: false)
            guard let image = result.results.first?.image else {
                Log.warn(.library, "mac library: trichrome row not added", ["error": result.results.first?.error ?? "-"])
                return
            }
            let row = PairRecord.Placed(source: source.id, image: image, path: url.path)
            guard model.library.frame(id)?.trichrome != nil else { await forgetRows([row]); return }
            var rows = try Self.trichromeRows()
            rows.placed[id.uuidString] = row
            try Self.recordTrichromes(rows)
            refreshDevelopInfo()
            if selectedSourceID == source.id {
                await refreshTree()
                await reload()
            }
        } catch {
            Log.warn(.library, "mac library: trichrome not indexed", ["error": error.localizedDescription])
        }
    }

    func trichromesRemoved(_ frames: [LibraryFrame]) {
        let projects = frames.filter { $0.trichrome != nil }
        guard !projects.isEmpty else { return }
        do {
            var rows = try Self.trichromeRows()
            var removed: [PairRecord.Placed] = []
            for project in projects {
                let url = Self.trichromeFile(project)
                if let row = rows.placed.removeValue(forKey: project.id.uuidString) { removed.append(row) }
                try? FileManager.default.removeItem(at: url)
            }
            try Self.recordTrichromes(rows)
            if !removed.isEmpty { Task { await forgetRows(removed) } }
        } catch {
            Log.warn(.library, "mac library: trichrome removal incomplete", ["error": error.localizedDescription])
        }
    }
}
