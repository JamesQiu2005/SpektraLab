//  MacExportPreviewCheck.swift — a debug build's proof, in the running app, that the Export page's preview is the
//  picture the page then writes (issue #148, 2026-11-20).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import <folder> \
//          --export-preview-check <dir> [--export-preview-check-break pass|marks]
//
//  `tools/export_preview_check.sh` runs it on a copy of a picture of the tree's. Writes `<dir>/report.json`, the two
//  pictures it compared (`preview-*.png`, `file.jpg`) and exits 0 when every check passes.
//
//  The report: "When exporting a photo, the image in the export preview appears darker and less saturated than the
//  preview in the Develop/Edit module. Upon exporting, the image matches what was seen in the edit." The preview drew
//  the open page's develop without Edit's layer (`MacShownFrame`): an edited copy is only of a kept develop.
//
//  The steps, on one photograph with Develop open on it:
//  P. **The preview against the file.** Edit's Exposure −1 EV and Saturation +40 (a layer nobody could miss), Enable
//     HDR off (the file's first picture is then the whole file), the recipe a 1,024 px sRGB JPEG. Develop's Export
//     opens the page (`router.present(.export)`); the page as the window holds it is drawn and cut to the viewer's
//     picture (`MacShownFrame.viewerRect`); the page's own Export is pressed and the file read back. Both are drawn
//     into the same 48 × 32 sRGB cells (a cell is a few hundred pixels of either: grain and the two sizes' resampling
//     average out), and held together: the median cell's luminance within `stopsBar` of a stop, and the cells' sRGB
//     codes within `codesBar` on average. Without the layer the preview is a stop brighter than the file. Held before
//     the press and after it (the viewer follows the batch, then rests on the picture again).
//  W. **A watermark's row picked** when Export is pressed: the canvas's overlay draws the 成片 marks then, and the
//     page's pass leaves them out (`watermarkOverlayLive`) — under the Export page there is no overlay, so the pass
//     must carry them while the page covers the canvas (`OpenFrameSession.canvasCovered`), and stop when it leaves.
//
//  `--export-preview-check-break pass` draws the viewer as 2.4.2 did (`MacShownFrame.drawsPagePass` off) and `marks`
//  leaves the session untold (`MacExportPage.coversCanvas` off); `asked`, `fallback` and `decoder` put back 2.4.2's three
//  rules the R steps hold (`MacExportPreviewRawCheck`). The check must be red on each.
//  Not in a release build.

#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import UIKit

@MainActor
enum MacExportPreviewCheck {
    /// The median cell's luminance, preview over file, in stops: within this of 0. Measured green (2026-11-20, an M3
    /// Max, the tree's plain_bund.jpg): see the report's `P` lines; the defect is 1.0.
    static let stopsBar = 0.12
    /// The cells' mean absolute difference in 8-bit sRGB codes, a channel.
    static let codesBar = 6.0

    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = arguments.firstIndex(of: "--export-preview-check") else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        guard i + 1 < arguments.count, arguments[i + 1].hasPrefix("/") else {
            print("export-preview-check: FAIL --export-preview-check takes an absolute folder; got \(i + 1 < arguments.count ? arguments[i + 1] : "nothing")")
            exit(2)
        }
        let out = URL(fileURLWithPath: arguments[i + 1])
        let broken = arguments.firstIndex(of: "--export-preview-check-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        switch broken {
        case "pass": MacShownFrame.drawsPagePass = false
        case "marks": MacExportPage.coversCanvas = false
        // The R steps' (`MacExportPreviewRawCheck`): 2.4.2's page asking once, LibRaw's failure as Apple's decode, a decode
        // reading Settings' decoder when it runs.
        case "asked": MacExportPage.asksOnce = true
        case "fallback": RawExposure.fallsBackToApple = true
        case "decoder": EngineHost.readsDecoderLate = true
        // R8's: tonight's first fix, a refused file a failure, nothing remembered and no Apple twin.
        case "refusal": EngineHost.noTwin = true; RawDecoderChoice.refuses = { _ in false }
        case nil: break
        default: print("export-preview-check: FAIL unknown --export-preview-check-break \(broken!)"); exit(2)
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let r = MacHistoryCheck.Report()
            r.prefix = "export-preview-check"
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], !home.isEmpty {
                if let broken { r.note("broken", ["rule": broken]) }
                await run(model, r, out: out)
            } else {
                r.check(false, "CFFIXED_USER_HOME is set (the debug build keeps its library where the person's is): refused to run")
            }
            let report: [String: Any] = ["steps": r.steps, "failures": r.failures, "checks": r.checks, "passed": r.failures.isEmpty,
                                         "broken": broken ?? ""]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("export-preview-check: wrote \(out.appending(path: "report.json").path), \(r.checks) checks, \(r.failures.count) failures")
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    // MARK: - pictures

    /// The page in front, as the window holds it (`MacExportCheck.snapshot`'s way), and its scale.
    static func drawnPage() -> CGImage? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return nil }
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        guard let view = top?.view, view.bounds.width > 0 else { return nil }
        let picture = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        return picture.cgImage
    }

    /// The viewer's picture cut from the page: `MacShownFrame.viewerRect` in the page's pixels, 2 % in from each side
    /// (the picture's own edge is antialiased against the ground).
    static func viewer(of page: CGImage, pageWidth: CGFloat) -> CGImage? {
        let r = MacShownFrame.viewerRect
        guard r.width > 8, r.height > 8, pageWidth > 0 else { return nil }
        let s = CGFloat(page.width) / pageWidth
        return page.cropping(to: r.insetBy(dx: r.width * 0.02, dy: r.height * 0.02).applying(CGAffineTransform(scaleX: s, y: s)).integral)
    }

    /// `image` in `w` × `h` sRGB cells, 8 bits, RGBX.
    private static func cells(_ image: CGImage, _ w: Int, _ h: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? buf : nil
    }

    private static func linear(_ c: UInt8) -> Double {
        let v = Double(c) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// How far a preview is from the file: the median cell's luminance ratio in stops (cells either picture has under
    /// 1 % or over 90 % are left out: a ratio means nothing at black or at the clip), the cells' mean absolute
    /// difference in codes, and the mean saturation of each ((max − min) / max, in linear light).
    static func compare(preview: CGImage, file: CGImage) -> (stops: Double, codes: Double, saturation: (preview: Double, file: Double), cells: Int)? {
        let w = 48, h = 32
        // The file is cut by the same 2 % the viewer's picture was.
        let whole = CGRect(x: 0, y: 0, width: file.width, height: file.height)
        guard let inner = file.cropping(to: whole.insetBy(dx: whole.width * 0.02, dy: whole.height * 0.02).integral),
              let a = cells(preview, w, h), let b = cells(inner, w, h) else { return nil }
        var stops: [Double] = [], codes = 0.0, sa = 0.0, sb = 0.0
        func y(_ p: [UInt8], _ i: Int) -> Double { 0.2126 * linear(p[i]) + 0.7152 * linear(p[i + 1]) + 0.0722 * linear(p[i + 2]) }
        func saturation(_ p: [UInt8], _ i: Int) -> Double {
            let c = [linear(p[i]), linear(p[i + 1]), linear(p[i + 2])]
            return (c.max()! - c.min()!) / max(c.max()!, 1e-6)
        }
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            for k in 0..<3 { codes += abs(Double(a[i + k]) - Double(b[i + k])) }
            sa += saturation(a, i); sb += saturation(b, i)
            let ya = y(a, i), yb = y(b, i)
            if ya > 0.01, yb > 0.01, ya < 0.9, yb < 0.9 { stops.append(log2(ya / yb)) }
        }
        guard !stops.isEmpty else { return nil }
        stops.sort()
        let n = Double(w * h)
        return (stops[stops.count / 2], codes / (n * 3), (sa / n, sb / n), stops.count)
    }

    static func write(_ image: CGImage, _ url: URL) {
        try? UIImage(cgImage: image).pngData()?.write(to: url)
    }

    // MARK: - the run

    private static func held(_ r: MacHistoryCheck.Report, _ name: String, _ preview: CGImage?, _ file: CGImage?) {
        guard let preview, let file, let c = compare(preview: preview, file: file) else {
            r.check(false, "P: \(name): the viewer's picture and the file are both there to compare"); return
        }
        r.note("P: \(name)", ["stops": (c.stops * 1000).rounded() / 1000, "codes": (c.codes * 100).rounded() / 100,
                                "saturation_preview": (c.saturation.preview * 1000).rounded() / 1000,
                                "saturation_file": (c.saturation.file * 1000).rounded() / 1000, "cells": c.cells])
        r.check(abs(c.stops) <= stopsBar, "P: \(name): the preview is as bright as the file (median cell \(String(format: "%+.3f", c.stops)) stop, bar \(stopsBar))")
        r.check(c.codes <= codesBar, "P: \(name): the preview's cells are the file's (mean difference \(String(format: "%.2f", c.codes)) codes, bar \(codesBar))")
    }

    private static func run(_ model: AppServices, _ r: MacHistoryCheck.Report, out: URL) async {
        // `--export-preview-check-raw`: the launch imported a RAW beside the JPEG (R).
        let photos = await MacHistoryCheck.photographs(model, atLeast: CommandLine.arguments.contains("--export-preview-check-raw") ? 2 : 1)
        guard let a = photos.first(where: { !$0.isRAW })?.id else { r.check(false, "a photograph imported"); return }
        // A scratch home's first launch offers the library's move into a catalog, a page over the window: while it is
        // up nothing else is presented, and the Export page never came (this check's first runs, 2026-11-20).
        if model.macLibrary.move.showsPage { model.macLibrary.move.notNow(); await MacMasksCheck.pause(1) }
        MacDevelopCarry.shared.frames = [a]
        model.router.toLibrary()
        guard let page = await MacMasksCheck.develop(model, a) else { r.check(false, "Develop opens on \(photos[0].fileName)"); return }
        r.check(page.developed != nil, "the photograph develops")
        if page.edit.hdr {
            let stamp = page.developed?.stamp
            page.switchHDR(false)
            _ = await MacMasksCheck.developed(page, model, from: stamp)
        }
        // Edit's layer, as a control sets it.
        page.changeEdit { $0.exposure = -1; $0.saturation = 40 }
        let current = await MacHistoryCheck.until(20, every: 50) { page.layer2.shown != nil && page.layer2.shownAdjustments == page.shownAdjustments }
        r.check(current, "the canvas draws Edit's layer (Exposure −1 EV, Saturation +40)")
        await MacMasksCheck.settle(model)

        // P. Develop's Export, a 1,024 px sRGB JPEG.
        var recipe = ExportRecipe(format: .jpeg, size: .longEdge(1024), colour: .sRGB, destination: .files)
        recipe.quality = 95
        model.settings.recipe = recipe
        let shown = MacExportCheck.pagesShown.count
        model.router.present(.export([a]))
        let appeared = await MacHistoryCheck.until(30) { MacExportCheck.pagesShown.count > shown }
        r.check(appeared, "P: Develop's Export opens the page")
        guard appeared else {
            r.note("P: the router", ["sheets": "\(model.router.sheets)", "cover": "\(String(describing: model.router.cover))",
                                    "pages": MacExportCheck.pagesShown.count])
            if let p = drawnPage() { write(p, out.appending(path: "page-not-opened.png")) }
            return
        }
        // The proof's numbers are asked by the first picture drawn (`GamutProof`), and the viewer's picture laid out.
        _ = await MacHistoryCheck.until(20, every: 100) { GamutProof.shared.ready.contains(.sRGB) && MacShownFrame.viewerRect.width > 8 }
        await MacMasksCheck.pause(1.5)
        let pageWidth = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first?.bounds.width }.first ?? 0
        let before = drawnPage().flatMap { viewer(of: $0, pageWidth: pageWidth) }
        if let before { write(before, out.appending(path: "preview-before.png")) }

        let exported = URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Exported")
        try? FileManager.default.removeItem(at: exported)
        r.check(MacExportCheck.pressFront(recipe: recipe), "P: the page's own Export is pressed")
        _ = await MacHistoryCheck.until(5, every: 20) { MacExportRun.shared.isRunning }
        _ = await MacHistoryCheck.until(300, every: 100) { !MacExportRun.shared.isRunning }
        var file: CGImage?
        if case .saved(let url)? = MacExportRun.shared.lines.first?.state {
            try? FileManager.default.copyItem(at: url, to: out.appending(path: "file.jpg"))
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) { file = CGImageSourceCreateImageAtIndex(src, 0, nil) }
        }
        r.check(file != nil, "P: the file is written")
        held(r, "before the press", before, file)
        await MacMasksCheck.settle(model)
        await MacMasksCheck.pause(1.0)
        let after = drawnPage().flatMap { viewer(of: $0, pageWidth: pageWidth) }
        if let after { write(after, out.appending(path: "preview-after.png")) }
        held(r, "after the batch", after, file)
        model.router.dismissAllSheets()
        await MacMasksCheck.pause(0.8)
        r.check(!page.canvasCovered, "P: the page gone, the canvas is its own again")

        // W. A watermark's row picked when Export is pressed.
        guard let png = MacWatermarkCheck.markPNG(), case .success(let added) = await model.watermarks.add(png, name: "Check mark") else {
            r.check(false, "W: the library takes the check's mark"); return
        }
        let placement = WatermarkPlacement(mark: added.mark.id, anchor: .br, dx: 0.1, dy: 0.1, size: 0.2, rotation: 0)
        MacHistoryCheck.gesture(page) { $0.watermarks = [placement] }
        await MacMasksCheck.settle(model)
        page.pick(row: .watermark(placement.id))
        await MacMasksCheck.pause(0.8)
        r.check(page.watermarkOverlayLive && page.layer2.marks == nil, "W: its row picked, the canvas draws the mark and the page's pass does not")
        let shownW = MacExportCheck.pagesShown.count
        model.router.present(.export([a]))
        _ = await MacHistoryCheck.until(30) { MacExportCheck.pagesShown.count > shownW }
        let carried = await MacHistoryCheck.until(10, every: 50) { page.layer2.marks != nil && page.layer2.shown != nil }
        r.check(carried, "W: under the Export page the pass carries the mark (covered \(page.canvasCovered))")
        await MacMasksCheck.pause(1.0)
        if let p = drawnPage().flatMap({ viewer(of: $0, pageWidth: pageWidth) }) { write(p, out.appending(path: "preview-watermark.png")) }
        model.router.dismissAllSheets()
        let back = await MacHistoryCheck.until(10, every: 50) { !page.canvasCovered && page.layer2.marks == nil }
        r.check(back, "W: the page gone, the canvas draws the mark itself again")

        // R. A RAW across a change of the RAW decoder (`MacExportPreviewRawCheck`).
        if !rawSkipped { await MacExportPreviewRawCheck.run(model, r, out: out, jpeg: a) }
    }

    /// `--export-preview-check-only-jpeg`: P and W alone (the self-test's runs of 2.4.2's two behaviours, which R cannot see).
    static var rawSkipped: Bool { CommandLine.arguments.contains("--export-preview-check-only-jpeg") }
}
#endif
