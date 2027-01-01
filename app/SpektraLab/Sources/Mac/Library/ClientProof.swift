import Foundation

/// A number belongs to the delivered sheet. Neither names nor current grid positions are identities.
struct ClientProof: Codable, Identifiable, Sendable {
    enum CodingKeys: String, CodingKey { case id, date, source, keys }
    struct Key: Codable, Hashable, Sendable {
        enum CodingKeys: String, CodingKey { case image, variant }
        let image: String
        let variant: String?
    }

    struct Matches: Equatable {
        var indices: [Int] = []
        var duplicates = 0
        var invalid: [String] = []
        var unavailable: [String] = []
    }

    enum Failure: Error { case ambiguous, incomplete }

    private static let alphabet = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
    let id: String
    let date: Date
    let source: UUID
    let keys: [Key]

    init(source: UUID, keys: [Key]) throws {
        guard !keys.isEmpty, Set(keys).count == keys.count else { throw Failure.ambiguous }
        // Avoid symbols that look alike on a printed page. Exclusive creation guards collisions.
        id = String((0..<8).map { _ in Self.alphabet.randomElement()! })
        date = Date()
        self.source = source
        self.keys = keys
    }

    func code(_ index: Int) -> String { id + String(format: "-%03d", index + 1) }

    func resolve(_ text: String, in current: [Key]) -> Matches {
        let codes = Dictionary(uniqueKeysWithValues: keys.indices.map { (code($0), keys[$0]) })
        let positions = Dictionary(grouping: current.indices, by: { current[$0] })
        var seen = Set<String>()
        var result = Matches()
        for part in text.split(whereSeparator: { $0.isWhitespace || ",;，；、".contains($0) }) {
            let token = part.uppercased()
            guard seen.insert(token).inserted else { result.duplicates += 1; continue }
            guard let key = codes[token] else { result.invalid.append(String(part)); continue }
            guard let rows = positions[key], rows.count == 1 else { result.unavailable.append(token); continue }
            result.indices.append(rows[0])
        }
        return result
    }

    func save(in folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: id + ".json")
        try JSONEncoder().encode(self).write(to: file, options: .withoutOverwriting)
    }

    static func saved(in folder: URL, source: UUID) throws -> [Self] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { file -> Self? in
                guard let batch = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: file)),
                      batch.id.count == 8, batch.id.allSatisfy({ alphabet.contains($0) }),
                      batch.id + ".json" == file.lastPathComponent, batch.source == source,
                      !batch.keys.isEmpty, Set(batch.keys).count == batch.keys.count else { return nil }
                return batch
            }
            .sorted { $0.date > $1.date }
    }
}
