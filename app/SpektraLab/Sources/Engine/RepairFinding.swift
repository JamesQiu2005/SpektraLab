//  RepairFinding.swift — 修复's canonical decode and what is done on it: 自动查找 (`RepairDetect`) and each repair's patch
//  (`RepairPass.chooseShift`), off the main actor. **Run once, stored as data**: what it finds and the patches it picks
//  become the edit's repairs (`RepairSpot`, `RepairLine`, each with its `shift`), and every tier heals those — a
//  preview never finds again, an export never searches.
//
//  **The canonical decode** is the source in S at 4,096 px on its long edge at most (the whole photograph after EXIF
//  orientation and, where the edit has it on, the decoder's lens correction; never a cut), scene-linear, in float: for a
//  RAW the app's own recipe (`RawExposure.prepared`, the edit's decode by the source's decoder) or its kept proxy where that
//  is the decoder's own and large enough, for
//  any other file ImageIO's picture made linear. As `SubjectFinder`'s rendition is made, but linear and float, so a
//  speck in a highlight is not clipped away. Kept for the focused frame, its decode's geometry and its decoder (`FindSource.tag`):
//  a hand repair placed after a find takes its patch from the same decode, at once.
//
//  An actor of its own: a decode is a second or two for a RAW, the find 0.15 s a megapixel (measured,
//  `tools/repair_find_selftest.swift`), a patch a few milliseconds.

import CoreGraphics
import CoreImage
import Foundation
import ImageIO

actor RepairFinding {
    static let shared = RepairFinding()
    /// The canonical decode's long edge at most.
    static let longEdge = 4096
    /// The finder's revision, written with what it found (`RepairFind.finder`).
    static let revision = 1

    enum Failure: Error, Equatable { case noSource(String), dropped }

    /// The canonical decode: linear sRGB, RGBA float, and S's size it stands for.
    struct Canonical: @unchecked Sendable {
        var tag: FindTag
        var width: Int, height: Int
        var pixels: [Float]
        var source: PixelSize
    }

    private var kept: Canonical?
    private var focused: FindTag?

    /// The frame and decode the page shows: a decode of another is let go.
    func focus(_ tag: FindTag?) {
        focused = tag
        if kept?.tag != tag { kept = nil }
    }

    /// The canonical decode of `source` (S being `size`), from the memo where it is there.
    func canonical(_ source: FindSource, size: PixelSize) throws -> Canonical {
        if let kept, kept.tag == source.tag { return kept }
        let made = try Self.decode(source, size: size)
        if focused == nil || focused == source.tag { kept = made }
        return made
    }

    // MARK: what the page asks

    /// 自动查找: the found spots (`dust`) or lines of `layer`, with their patches, replacing the layer's found ones of that
    /// kind; the layer's hand repairs are kept and kept clear of. Returns the layer as it is then.
    func find(_ dust: Bool, in layer: RepairLayer, sensitivity: Double, source: FindSource, size: PixelSize) throws -> RepairLayer {
        let c = try canonical(source, size: size)
        var lum = [Float](repeating: 0, count: c.width * c.height)
        for i in 0..<(c.width * c.height) {
            lum[i] = log(max(0.2126 * c.pixels[i * 4] + 0.7152 * c.pixels[i * 4 + 1] + 0.0722 * c.pixels[i * 4 + 2], 0) + 1e-4)
        }
        let found = RepairDetect.find(lum: lum, width: c.width, height: c.height, sensitivity: sensitivity, dust: dust, scratches: !dust)
        let L = Double(max(c.width, c.height))
        var out = layer
        if dust {
            out.spots = layer.spots.filter { !$0.found } + found.spots.map {
                RepairSpot(centre: MaskPoint($0.x / Double(c.width), $0.y / Double(c.height)), radius: $0.radius / L, found: true)
            }
            out.dust = RepairFind(sensitivity: sensitivity, found: found.spots.count, capped: found.cappedSpots > 0, finder: Self.revision)
        } else {
            out.lines = layer.lines.filter { !$0.found } + found.lines.map { l in
                RepairLine(points: l.points.map { MaskPoint($0.0 / Double(c.width), $0.1 / Double(c.height)) }, radius: l.radius / L, found: true)
            }
            out.scratches = RepairFind(sensitivity: sensitivity, found: found.lines.count, capped: found.cappedLines > 0, finder: Self.revision)
        }
        return Self.patched(out, on: c)
    }

    /// A repair made by hand: its patch chosen on the canonical decode, clear of every repair the layer holds and inside
    /// the picture's cut (`inside`, `RepairPass.inside`): one outside it would be refused at the develop. A clone always
    /// has a donor: where nothing matches, one beside it (`RepairPass.besideShift`), for the person to drag.
    func place(_ id: UUID, in layer: RepairLayer, source: FindSource, size: PixelSize, inside: [MaskPoint]?) throws -> (any RepairMark)? {
        guard var mark = layer.mark(id) else { return nil }
        let c = try canonical(source, size: size)
        mark.shift = Self.patch(mark, in: layer, on: c, inside: inside)
        return mark
    }

    static func patch(_ mark: any RepairMark, in layer: RepairLayer, on c: Canonical, inside: [MaskPoint]?) -> RepairShift? {
        let map = RepairPass.Map(frameToSource: .identity, source: c.source, inside: inside, width: c.width, height: c.height)
        let r = RepairPass.Repair(mark)
        let occupied = RepairPass.occupancy(RepairRules.inOrder(layer).map { .init($0) }, map: map, width: c.width, height: c.height)
        let found = c.pixels.withUnsafeBufferPointer {
            RepairPass.chooseShift(r, map: map, image: $0.baseAddress!, width: c.width, height: c.height, channels: 4, occupied: occupied)
        }.flatMap { RepairPass.donorFits(r, shift: $0, source: c.source, inside: inside) ? $0 : nil }
        guard mark.mode == .clone else { return found }
        return found.map { RepairPass.snapped($0, source: c.source) }
            .flatMap { RepairPass.donorFits(r, shift: $0, source: c.source, inside: inside) ? $0 : nil }
            ?? RepairPass.besideShift(r, source: c.source, inside: inside)
    }

    /// Each repair of `layer` without a patch given one (a found one's, a hand one's), on `c`.
    static func patched(_ layer: RepairLayer, on c: Canonical) -> RepairLayer {
        var out = layer
        let all = out.spots.map(RepairPass.Repair.init) + out.lines.map(RepairPass.Repair.init)
        let map = RepairPass.Map(frameToSource: .identity, source: c.source, inside: nil, width: c.width, height: c.height)
        let occupied = RepairPass.occupancy(all, map: map, width: c.width, height: c.height)
        c.pixels.withUnsafeBufferPointer { buf in
            for i in out.spots.indices where out.spots[i].shift == nil {
                out.spots[i].shift = RepairPass.chooseShift(.init(out.spots[i]), map: map, image: buf.baseAddress!, width: c.width,
                                                            height: c.height, channels: 4, occupied: occupied)
            }
            for i in out.lines.indices where out.lines[i].shift == nil {
                out.lines[i].shift = RepairPass.chooseShift(.init(out.lines[i]), map: map, image: buf.baseAddress!, width: c.width,
                                                            height: c.height, channels: 4, occupied: occupied)
            }
        }
        return out
    }

    // MARK: the decode

    static func decode(_ source: FindSource, size: PixelSize) throws -> Canonical {
        let edge = longEdge
        var image: CIImage
        if source.isRAW {
            if let kept = source.kept(source.proxy), max(kept.header.width, kept.header.height) >= edge {
                image = RawExposure.scaled(RawProxy.image(kept.header, pixels: kept.pixels), toLongEdge: edge)
            } else {
                guard let prepared = try source.prepared(longEdge: edge, noSource: Failure.noSource) else {
                    throw Failure.noSource(source.url.lastPathComponent)
                }
                image = prepared.image
            }
        } else {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: edge,
                                            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
            guard let s = CGImageSourceCreateWithURL(source.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let small = CGImageSourceCreateThumbnailAtIndex(s, 0, options as CFDictionary) else {
                throw Failure.noSource(source.url.lastPathComponent)
            }
            image = CIImage(cgImage: small)
        }
        let extent = image.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 0, h > 0 else { throw Failure.noSource("an empty picture") }
        image = image.transformed(by: .init(translationX: -extent.origin.x, y: -extent.origin.y))
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let ctx = CIContext(options: [.workingColorSpace: linear, .workingFormat: CIFormat.RGBAf, .cacheIntermediates: false])
        var px = [Float](repeating: 0, count: w * h * 4)
        let bands = max(1, Int((Double(w * h) / 4_000_000).rounded(.up)))
        px.withUnsafeMutableBytes { raw in
            for b in 0..<bands {
                autoreleasepool {
                    let r0 = h * b / bands, r1 = h * (b + 1) / bands
                    ctx.render(image, toBitmap: raw.baseAddress! + r0 * w * 16, rowBytes: w * 16,
                               bounds: CGRect(x: 0, y: h - r1, width: w, height: r1 - r0), format: .RGBAf, colorSpace: linear)
                }
            }
        }
        ctx.clearCaches()
        return Canonical(tag: source.tag, width: w, height: h, pixels: px, source: size)
    }
}
