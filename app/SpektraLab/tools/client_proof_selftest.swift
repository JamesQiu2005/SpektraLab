import Foundation

@main enum ClientProofTests {
    static func main() throws {
        typealias Key = ClientProof.Key
        let source = UUID()
        let a = Key(image: "photoA", variant: "v1")
        let b = Key(image: "photoB", variant: "v1")
        let c = Key(image: "photoA", variant: "v2")
        let original = try ClientProof(source: source, keys: [a, b, c])
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try original.save(in: folder)
        do { try original.save(in: folder); fatalError("batch overwritten") } catch {}
        let batches = try ClientProof.saved(in: folder, source: source)
        let other = try ClientProof.saved(in: folder, source: UUID())
        precondition(other.isEmpty && batches.count == 1)
        let proof = batches[0]
        let ids = [0, 1, 2].map(proof.code)
        let second = try ClientProof(source: source, keys: [c, b, a])
        let text = [ids[2].lowercased(), ids[0], ids[2], "123", second.code(0), proof.code(10)].joined(separator: "，\n")
        let result = proof.resolve(text, in: [b, c, a])
        precondition(result.indices == [1, 2] && result.duplicates == 1)
        precondition(result.invalid == ["123", second.code(0), proof.code(10)])
        precondition(second.resolve(ids[2], in: [a, b, c]).indices.isEmpty)
        let stale = proof.resolve(ids.joined(separator: ";"), in: [a, a, b])
        precondition(stale.indices == [2] && stale.unavailable == [ids[0], ids[2]])
        do { _ = try ClientProof(source: source, keys: [a, a]); fatalError("ambiguous keys") } catch {}
        print("Client proofs passed: source, persisted batch, collision, separate images, variants, reorder, invalid, duplicates, missing and ambiguous.")
    }
}
