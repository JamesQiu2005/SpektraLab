//  MacRepairCheck.swift — 修复 in the running app, driven as the page drives it (tools/repair_check.sh).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import DIR \
//          --repair-check OUT --repair-truth JSON [--capture-window DIR]
//
//  One photograph with dust and scratches of known place (`tools/repair_dusty.swift`), opened in Develop:
//
//    - **a repair layer** from the panel's + (`makeRepairLayer`): picked, one step "New Repair Layer";
//    - **自动查找** of dust, then of scratches: what it found against where the defects were laid (recall, and finds that
//      are none of them), each one step;
//    - **by hand**: a spot clicked where a laid one was left unfound (or anywhere, where none was), a scratch dragged;
//      each one step with its patch chosen;
//    - **the picture**: the develop after the repairs differs from the one before inside the repairs and not outside;
//    - **delete, Undo, Redo** of a repair picked on the canvas;
//    - **the export against the canvas**: a PNG at the page's size against the page's picture (16 × 16 block means, the
//      finished layers' bar: mean ≤ 3), with the film and with 应用胶片模拟 off;
//    - **the eye**: the layer off develops the picture as it was without it;
//    - a capture of the window at each stage where `--capture-window` is given.
//
//  Writes `<out>/repair-check.json` and the pictures. Exit 0 when every step is as it should be. Not in a release build.

#if DEBUG && SPK_ENGINE
import CoreGraphics
import Foundation
import ImageIO
import UIKit

@MainActor
enum MacRepairCheck {
    private struct Step: Encodable { var name: String; var ok: Bool; var detail: String; var seconds: Double }
    struct Truth: Decodable { var width: Int; var height: Int; var spots: [[String: Double]]; var lines: [[[Double]]] }

    static func run(_ model: AppServices, arguments: [String] = CommandLine.arguments) {
        // Where a clone lands (tools/repair_check.sh's part 3).
        #if targetEnvironment(macCatalyst)
        if let i = arguments.firstIndex(of: "--repair-place"), i + 1 < arguments.count {
            let broken = arguments.firstIndex(of: "--repair-place-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
            return MacRepairPlaceCheck.run(model, out: URL(fileURLWithPath: arguments[i + 1], isDirectory: true), broken: broken)
        }
        #endif
        guard let i = arguments.firstIndex(of: "--repair-check"), i + 1 < arguments.count else { return }
        let out = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
        var truth: Truth?
        if let j = arguments.firstIndex(of: "--repair-truth"), j + 1 < arguments.count,
           let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[j + 1])) { truth = try? JSONDecoder().decode(Truth.self, from: data) }
        Task { await walk(model, out: out, truth: truth) }
    }

    private static func walk(_ m: AppServices, out: URL, truth: Truth?) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var steps: [Step] = []
        var clock = Date()
        func step(_ name: String, _ ok: Bool, _ detail: String) {
            steps.append(Step(name: name, ok: ok, detail: detail, seconds: Date().timeIntervalSince(clock)))
            print("repair-check: \(ok ? "ok  " : "FAIL") \(name) -- \(detail)")
            clock = Date()
        }
        defer {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? enc.encode(steps).write(to: out.appendingPathComponent("repair-check.json"))
            print("repair-check: done, \(steps.filter(\.ok).count) of \(steps.count) as they should be")
            exit(steps.allSatisfy(\.ok) && !steps.isEmpty ? 0 : 1)
        }
        guard let truth else { return step("the defects' places", false, "no --repair-truth") }
        var photo: LibraryFrame?
        for _ in 0..<900 {
            if let p = m.library.frames.first(where: { !$0.isComposite && !$0.isDemo }), !p.develop.isBusy { photo = p; break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // The library's one-time move into a catalog covers the window: put away, as "Not Now" does.
        MacLibraryUI.store(m).move.dismiss()
        guard let photo, let s = await MacMasksCheck.develop(m, photo.id) else { return step("the page", false, "no photograph developed") }
        let id = photo.id
        let tools = RepairTools.shared
        step("the page", true, "\(photo.fileName), \(photo.originalSize.width) x \(photo.originalSize.height)")
        guard let before = s.developedCGImage else { return step("the develop", false, "none") }
        write(before, out.appendingPathComponent("0-before.png"))

        // 修复: the 图层 panel's own tool, pressed through its own cell's action (DESIGN 2.5.0 §15; it was the head's
        // 新建修复图层 disc). The model's `makeRepairLayer` is not called here: driven directly it stayed green while the
        // feature had no way in.
        let made = await pressRepairButton(s)
        let label = await MacMasksCheck.lastLabel(m, id)
        step("a repair layer from its own button", made != nil && s.layerPick == .repair(made ?? UUID()) && label == "New Repair Layer",
             "picked \(s.layerPick.key), the step \(label)")
        guard let layerID = made else { return }
        await MacMasksCheck.settle(m)
        MacWindowCapture.capture(named: "1-layer")

        // 自动查找: dust.
        tools.tool = .dust
        s.findRepairs(.dust)
        let started = Date()
        _ = await MacMasksCheck.until(120, every: 100) { tools.finding == nil && s.pickedRepairLayer?.dust != nil }
        let findSeconds = Date().timeIntervalSince(started)
        let layer = s.pickedRepairLayer
        let found = layer?.spots.filter(\.found) ?? []
        let laid = truth.spots
        let L = Double(max(truth.width, truth.height))
        func near(_ a: MaskPoint, _ b: [String: Double], within px: Double) -> Bool {
            hypot((a.x - b["x"]!) * Double(truth.width), (a.y - b["y"]!) * Double(truth.height)) <= px
        }
        let hit = laid.filter { t in found.contains { near($0.centre, t, within: max(4, t["r"]! * L * 1.2)) } }
        let extra = found.filter { f in !laid.contains { near(f.centre, $0, within: max(4, $0["r"]! * L * 1.2)) } }
        let patched = found.filter { $0.shift != nil }.count
        step("自动查找 finds the dust", Double(hit.count) >= 0.75 * Double(laid.count) && extra.count <= 3,
             String(format: "%d of %d laid spots found, %d finds that are none (%.1f s); %d of %d healed from a patch; the step %@",
                    hit.count, laid.count, extra.count, findSeconds, patched, found.count, await MacMasksCheck.lastLabel(m, id)))

        // Scratches.
        tools.tool = .scratches
        s.findRepairs(.scratches)
        _ = await MacMasksCheck.until(120, every: 100) { tools.finding == nil && s.pickedRepairLayer?.scratches != nil }
        let lines = s.pickedRepairLayer?.lines.filter(\.found) ?? []
        /// A point's distance in pixels to a laid scratch (its segments).
        func toLaid(_ p: MaskPoint, _ t: [[Double]]) -> Double {
            var best = Double.infinity
            for i in 0..<max(t.count - 1, 0) {
                let ax = t[i][0] * Double(truth.width), ay = t[i][1] * Double(truth.height)
                let bx = t[i + 1][0] * Double(truth.width), by = t[i + 1][1] * Double(truth.height)
                let px = p.x * Double(truth.width), py = p.y * Double(truth.height)
                let l2 = (bx - ax) * (bx - ax) + (by - ay) * (by - ay)
                let u = l2 > 0 ? min(max(((px - ax) * (bx - ax) + (py - ay) * (by - ay)) / l2, 0), 1) : 0
                best = min(best, hypot(px - (ax + u * (bx - ax)), py - (ay + u * (by - ay))))
            }
            return best
        }
        let linesHit = truth.lines.filter { t in lines.contains { l in l.unpacked.allSatisfy { toLaid($0, t) < 8 } } }
        step("自动查找 finds the scratches", linesHit.count >= 1,
             "\(linesHit.count) of \(truth.lines.count) laid scratches found, \(lines.count) lines in all (said, not held: the finder's recall of lines is low on texture)")

        // By hand: a spot where a laid one was left (or at the first laid one's place, moved a little), a scratch dragged.
        let target = laid.first { t in !hit.contains { $0 == t } } ?? laid[0]
        let countBefore = s.pickedRepairLayer?.count ?? 0
        tools.tool = .dust
        s.addRepair(spot: MaskPoint(target["x"]! + 0.002, target["y"]! + 0.002))
        _ = await MacMasksCheck.until(30, every: 50) { (s.pickedRepairLayer?.count ?? 0) > countBefore }
        let handSpot = s.pickedRepairLayer?.spots.last
        step("a spot by hand", handSpot != nil && handSpot?.found == false && s.repairSelection == handSpot?.id,
             "count \(countBefore) → \(s.pickedRepairLayer?.count ?? 0), patch \(handSpot?.shift != nil ? "chosen" : "none (the membrane)"), the step \(await MacMasksCheck.lastLabel(m, id))")
        s.addRepair(line: [MaskPoint(0.62, 0.62), MaskPoint(0.64, 0.66), MaskPoint(0.66, 0.70)])
        _ = await MacMasksCheck.until(30, every: 50) { (s.pickedRepairLayer?.lines.filter { !$0.found }.count ?? 0) >= 1 }
        step("a scratch by hand", (s.pickedRepairLayer?.lines.filter { !$0.found }.count ?? 0) == 1, "the step \(await MacMasksCheck.lastLabel(m, id))")
        await MacMasksCheck.settle(m)
        MacWindowCapture.capture(named: "2-repairs")
        // Repair owns the canvas: the marks are saved and outlined, and developed when asked (Develop Now) or on leaving.
        s.developRepairsNow()
        await MacMasksCheck.settle(m)

        // The picture moved inside the repairs and not outside.
        guard let after = s.developedCGImage else { return step("the develop after", false, "none") }
        write(after, out.appendingPathComponent("1-after.png"))
        let all = (s.pickedRepairLayer?.spots ?? [])
        let inside = meanDifference(before, after, at: all.map { ($0.centre, $0.radius) }, inside: true)
        let outside = meanDifference(before, after, at: all.map { ($0.centre, $0.radius) }, inside: false)
        // The film's grain is the same frame's (the same seed), so outside the holes the two develops are alike.
        step("the repairs heal the picture where they are", inside > 4 * max(outside, 0.25),
             String(format: "inside the spots %.2f sRGB codes moved, outside %.2f", inside, outside))

        // Delete the picked repair, Undo, Redo.
        let n = s.pickedRepairLayer?.count ?? 0
        s.deleteSelectedRepair()
        let deleted = (s.pickedRepairLayer?.count ?? 0) == n - 1
        let delLabel = await MacMasksCheck.lastLabel(m, id)
        s.undo()
        let undone = (s.pickedRepairLayer?.count ?? 0) == n
        s.redo()
        let redone = (s.pickedRepairLayer?.count ?? 0) == n - 1
        step("delete, Undo, Redo", deleted && undone && redone, "\(n) → \(n - 1) → \(n) → \(n - 1); the step \(delLabel)")
        s.developRepairsNow()
        await MacMasksCheck.settle(m)

        // The export against the canvas, with the film.
        if let page = s.developedCGImage, let file = await exported(m, id, longEdge: max(page.width, page.height), as: out.appendingPathComponent("2-export.png")) {
            let d = difference(page, file)
            write(page, out.appendingPathComponent("2-page.png"))
            step("the export against the canvas", d.mean <= 3, String(format: "mean %.2f, worst %.2f sRGB codes (bar: mean 3); %dx%d", d.mean, d.worst, file.width, file.height))
        } else { step("the export against the canvas", false, "no export") }

        // With 应用胶片模拟 off: Apple's decode, healed by the same pass.
        s.change { $0.setAppliesFilm(false) }
        _ = await MacMasksCheck.until(60, every: 100) { s.developed?.stamp != nil && !s.isCatchingUp }
        await MacMasksCheck.settle(m)
        if let page = s.developedCGImage, let file = await exported(m, id, longEdge: max(page.width, page.height), as: out.appendingPathComponent("3-export-filmoff.png")) {
            let d = difference(page, file)
            write(page, out.appendingPathComponent("3-page-filmoff.png"))
            step("film off: the export against the canvas", d.mean <= 3, String(format: "mean %.2f, worst %.2f", d.mean, d.worst))
        } else { step("film off: the export against the canvas", false, "no export") }
        MacWindowCapture.capture(named: "3-filmoff")
        s.change { $0.setAppliesFilm(true) }
        await MacMasksCheck.settle(m)

        // The eye: off is the picture without the layer.
        s.setRepairOn(layerID, false)
        s.developRepairsNow()
        await MacMasksCheck.settle(m)
        if let off = s.developedCGImage {
            let back = meanDifference(before, off, at: all.map { ($0.centre, $0.radius) }, inside: true)
            step("the eye off develops the picture without its repairs", back < 0.5 * max(inside, 1),
                 String(format: "inside the spots %.2f from the develop before any repair (with them %.2f)", back, inside))
        }
        s.setRepairOn(layerID, true)
        s.developRepairsNow()
        await MacMasksCheck.settle(m)
        // Kept: the library's record (`repairs.json`) holds the layer.
        try? await Task.sleep(for: .seconds(2))
        m.library.persistence?.saveNow(m.library.frames, folders: [], selectedID: nil)
        let file = m.library.persistence?.repairsURL
        let kept = file.flatMap { RepairShelf.read(try? Data(contentsOf: $0)).repairs[id] }
        step("repairs.json keeps the layer", kept?.first?.id == layerID, "\(kept?.first?.count ?? 0) repairs kept for the frame")
        MacWindowCapture.capture(named: "4-end")
    }

    // MARK: helpers

    /// The 图层 panel's 修复 tool pressed (`MacDriver.repairLayer`, heard by the tool row itself while it is drawn): the
    /// picked repair layer's id once the column is its page, nil when nothing answered in 10 s.
    static func pressRepairButton(_ s: OpenFrameSession) async -> UUID? {
        NotificationCenter.default.post(name: MacDriver.repairLayer, object: nil)
        _ = await MacMasksCheck.until(10, every: 50) { s.layerPick.repairID != nil && s.pickedRepairLayer != nil }
        return s.layerPick.repairID
    }

    /// The mean of the two pictures' difference in sRGB codes, inside the given discs (S, metric radius) or outside them.
    static func meanDifference(_ a: CGImage, _ b: CGImage, at discs: [(MaskPoint, Double)], inside: Bool) -> Double {
        guard let x = rgb(a), let y = rgb(b, size: (a.width, a.height)) else { return 255 }
        let w = a.width, h = a.height, L = Double(max(w, h))
        var sum = 0.0, n = 0.0
        for j in stride(from: 0, to: h, by: 2) {
            for i in stride(from: 0, to: w, by: 2) {
                let inDisc = discs.contains { c, r in hypot(Double(i) + 0.5 - c.x * Double(w), Double(j) + 0.5 - c.y * Double(h)) <= r * L }
                let nearDisc = discs.contains { c, r in hypot(Double(i) + 0.5 - c.x * Double(w), Double(j) + 0.5 - c.y * Double(h)) <= r * L * 3 + 6 }
                guard inside ? inDisc : !nearDisc else { continue }
                let k = (j * w + i) * 4
                sum += (abs(Double(x[k]) - Double(y[k])) + abs(Double(x[k + 1]) - Double(y[k + 1])) + abs(Double(x[k + 2]) - Double(y[k + 2]))) / 3
                n += 1
            }
        }
        return n == 0 ? 0 : sum / n
    }

    static func rgb(_ image: CGImage, size: (Int, Int)? = nil) -> [UInt8]? {
        let (w, h) = size ?? (image.width, image.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }

    static func exported(_ model: AppServices, _ id: LibraryFrame.ID, longEdge: Int, as file: URL) async -> CGImage? {
        var recipe = ExportRecipe()
        recipe.format = .png
        recipe.size = .longEdge(longEdge)
        model.exporter.start([id], recipe: recipe)
        for _ in 0..<1800 {
            if let b = model.exporter.batch, b.finished { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let url = model.exporter.batch?.files.first else { return nil }
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.copyItem(at: url, to: file)
        // Read whole into memory: the next batch deletes this one's files (`ExportService.discardFiles`), and an image
        // made from a source on its URL decodes lazily — a second export used to leave the first's picture unreadable.
        guard let data = try? Data(contentsOf: file), let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        return image
    }

    /// 16 x 16 block means in sRGB codes: the mean difference and the worst block's.
    static func difference(_ a: CGImage, _ b: CGImage) -> (mean: Double, worst: Double) {
        guard let x = rgb(a, size: (16, 16)), let y = rgb(b, size: (16, 16)) else { return (255, 255) }
        var sum = 0.0, worst = 0.0
        for i in 0..<256 {
            let d = (abs(Double(x[4 * i]) - Double(y[4 * i])) + abs(Double(x[4 * i + 1]) - Double(y[4 * i + 1])) + abs(Double(x[4 * i + 2]) - Double(y[4 * i + 2]))) / 3
            sum += d; worst = max(worst, d)
        }
        return (sum / 256, worst)
    }

    static func write(_ image: CGImage, _ url: URL) { try? UIImage(cgImage: image).pngData()?.write(to: url) }
}
#endif
