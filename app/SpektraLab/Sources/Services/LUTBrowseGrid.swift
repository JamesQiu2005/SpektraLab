// The editor has one tile per usable LUT. Maintenance rows, missing
// references and the explicit None command do not take a place in the grid.
import Foundation

struct LUTBrowseGrid {
    enum Group: Hashable { case imported, adobe, named(String) }
    enum Scope: Hashable { case all, imported, adobe, named(String) }
    struct Section: Identifiable {
        let id: Group
        let items: [LUTAsset]
        let folded: Bool
    }
    enum Direction { case left, right, up, down, first, last }
    let sections: [Section]
    let ids: [String]
    private let rows: [[String]]
    static let gap = 8.0

    static func height(available: Double, count: Int, viewport: Double = 420, content: Double = 362) -> Double {
        // In a short column bring the bottom of the section into view:
        // one toolbar row (28 + 5) and the section inset (10 + 2) stay out
        // of the scrollable grid. A folded group needs only its header.
        let short = min(186, max(112, viewport - 45))
        let room = available < 144 ? short : available
        return min(count <= 2 ? 199 : 362, max(1, content.rounded(.up)), room.rounded(.down))
    }

    // When a search goes from no matches to one row, LazyVGrid can report
    // its initial estimate for as long as the bottom of the photos is clipped.
    // Give it room for the header (26 + 10), the image, the caption and
    // its insets. Keep the same budget for the tile and for its scroll view.
    struct TileMetrics {
        let lines: Int
        let photo: Double
        private let row: Double

        init(width: Double, limit: Double) {
            lines = limit < 130 ? 1 : 2
            let extra: Double = lines == 1 ? 70 : 85
            photo = min((width * 0.73).rounded(), max(42, limit - extra))
            row = min(limit, photo + extra)
        }

        func measuredHeight(_ measured: Double, hasPictures: Bool) -> Double {
            min(362, max(hasPictures ? row : 0, measured.rounded(.up)))
        }
    }

    static func revealBottom(section: Double, viewport: Double) -> Bool {
        viewport > 0 && section > viewport + 0.5
    }

    static func columns(width: Double) -> Int {
        min(5, max(1, Int((width + gap) / (96 + gap))))
    }

    init(_ matches: [LUTAsset], present: Set<String>, columns: Int,
         scope: Scope = .all, onlyFavorites: Bool = false, folded: Set<Group> = [],
         favorite: (LUTAsset) -> Bool = { _ in false },
         adobe: (LUTAsset) -> Bool = { _ in false },
         group: (LUTAsset) -> String? = { _ in nil }) {
        var buckets: [Group: [LUTAsset]] = [:], order: [Group] = []
        for asset in matches where present.contains(asset.id) && (!onlyFavorites || favorite(asset)) {
            let source = adobe(asset)
            let name = group(asset)
            switch scope {
            case .all: break
            case .adobe: guard source else { continue }
            case .imported: guard !source else { continue }
            case .named(let key): guard name == key else { continue }
            }
            let key = name.map(Group.named) ?? (source ? .adobe : .imported)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(asset)
        }
        sections = order.map { Section(id: $0, items: buckets[$0] ?? [], folded: folded.contains($0)) }
        let n = max(1, columns)
        var lines: [[String]] = []
        for section in sections where !section.folded {
            let keys = section.items.map(\.id)
            for i in stride(from: 0, to: keys.count, by: n) {
                lines.append(Array(keys[i..<min(i + n, keys.count)]))
            }
        }
        rows = lines
        ids = lines.flatMap { $0 }
    }

    /// Vertical moves cross headers without including them as candidates.
    /// At a short final row the nearest existing column wins.
    func step(_ cursor: String?, _ direction: Direction) -> String? {
        switch direction {
        case .first: return ids.first
        case .last: return ids.last
        default: break
        }
        guard let cursor, let i = ids.firstIndex(of: cursor) else {
            return direction == .left || direction == .up ? ids.last : ids.first
        }
        switch direction {
        case .left: return ids[max(i - 1, 0)]
        case .right: return ids[min(i + 1, ids.count - 1)]
        default:
            guard let row = rows.firstIndex(where: { $0.contains(cursor) }),
                  let col = rows[row].firstIndex(of: cursor) else { return nil }
            let next = row + (direction == .up ? -1 : 1)
            guard rows.indices.contains(next) else { return cursor }
            return rows[next][min(col, rows[next].count - 1)]
        }
    }
}
