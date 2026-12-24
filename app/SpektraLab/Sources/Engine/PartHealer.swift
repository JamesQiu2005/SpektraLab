//  PartHealer.swift — 修复's repairs on a part of the frame, healed as the whole frame would be (2.5.0 DESIGN §14).
//
//  `RepairPass` is the healing, and nothing of it is here: it is handed a plane of the whole frame's shape, on which only
//  the pixels a part needs were decoded, and counts in the frame's own pixels — so a repair on the part is the repair on
//  the frame, to the bit. The plane is asked of the system and never filled: memory is what is touched, about the part.
//
//  **What the part needs** (`needs`): every repair whose hole meets it; what those read — the hole, its edge, the donor's
//  place; and every repair made before them that writes there, for a repair reads the frame as repaired so far. The rest
//  of the photograph's repairs are left out, whose pixels are not here.

#if SPK_ENGINE
import CoreGraphics
import Foundation
import Metal
import simd

enum PartHealer {
    struct Needs: Equatable {
        /// What is decoded: the part, and what its repairs read outside it.
        var at: PixelRect
        /// The repairs that touch it, as indices into the ask's, in their order.
        var repairs: [Int]
    }

    static func needs(_ ask: RepairPass.Ask, part: PixelRect, frame: PixelSize) -> Needs {
        let map = RepairPass.Map(ask, width: frame.width, height: frame.height)
        let whole = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        // Each repair's hole and what it reads, with room for a soft pixel, ∂Ω and a bilinear sample.
        let boxes: [(write: CGRect, read: CGRect)] = ask.repairs.map { r in
            guard !r.points.isEmpty else { return (.null, .null) }
            let (lo, hi) = RepairPass.placed(r, map).box
            let w = CGRect(x: lo.x, y: lo.y, width: hi.x - lo.x, height: hi.y - lo.y).insetBy(dx: -5, dy: -5)
            var read = w
            if let s = r.shift {
                let corners = [SIMD2(Double(w.minX), Double(w.minY)), SIMD2(Double(w.maxX), Double(w.minY)),
                               SIMD2(Double(w.maxX), Double(w.maxY)), SIMD2(Double(w.minX), Double(w.maxY))]
                // The pass takes one offset at the shape's own point where the frame is affine to S, S itself where not:
                // each point's offset, and all of them within the box.
                for p in r.points {
                    let d = map.shift(s, at: p), c = corners.map { map.donor($0, s, constant: d) }
                    let a = c.reduce(c[0], simd_min), b = c.reduce(c[0], simd_max)
                    read = read.union(CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).insetBy(dx: -3, dy: -3))
                }
            }
            return (w.intersection(whole), read.intersection(whole))
        }
        var wanted = [CGRect(x: part.x, y: part.y, width: part.width, height: part.height)], took = Set<Int>()
        // Backwards: a repair writes where a later one, already taken, reads.
        for i in ask.repairs.indices.reversed() where !boxes[i].write.isNull && wanted.contains(where: { $0.intersects(boxes[i].write) }) {
            took.insert(i)
            wanted.append(boxes[i].read)
        }
        let all = wanted.reduce(CGRect.null) { $0.union($1) }.integral.intersection(whole)
        return Needs(at: PixelRect(x: Int(all.minX), y: Int(all.minY), width: Int(all.width), height: Int(all.height)),
                     repairs: took.sorted())
    }

    /// `part` of the frame, its repairs healed: `decode` fills the rectangle it is handed on a plane of the frame's shape.
    static func frame(_ ask: RepairPass.Ask, part: PixelRect, frame: PixelSize, device: MTLDevice,
                      decode: (PixelRect, UnsafeMutableRawPointer) throws -> Void) throws -> (DecodedFrame, RepairPass.Stats) {
        let needs = needs(ask, part: part, frame: frame), length = frame.width * frame.height * 16
        guard let plane = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), plane != MAP_FAILED else {
            throw EngineError.resource("no room for the repairs' part of the frame")
        }
        defer { munmap(plane, length) }
        try decode(needs.at, plane)
        var few = ask
        few.repairs = needs.repairs.map { ask.repairs[$0] }
        let stats = RepairPass.heal(few, into: plane.assumingMemoryBound(to: Float.self), width: frame.width, height: frame.height, channels: 4)
        guard let buffer = device.makeBuffer(length: part.width * part.height * 16, options: .storageModeShared) else {
            throw EngineError.resource("no buffer for a part of the decode")
        }
        for y in 0..<part.height {
            memcpy(buffer.contents() + y * part.width * 16, plane + ((part.y + y) * frame.width + part.x) * 16, part.width * 16)
        }
        return (DecodedFrame(buffer: buffer, size: part.size, channels: 4), stats)
    }
}
#endif
