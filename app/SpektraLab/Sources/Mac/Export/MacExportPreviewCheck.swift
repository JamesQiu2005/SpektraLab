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
//  S. **A print's size and the resolution tag** (2.5.0, DESIGN §8.1): five recipes pressed into the page's own Export
//     (print sizes in inches and centimetres, one larger than the picture; a pixel size tagged; one untagged), each file
//     read back by ImageIO against the plan the Size page's lines are made of (`sizes`).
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
        // S's: 2.4.2's writer, which wrote no resolution whatever was asked.
        case "resolution": ExportWriter.dropsResolution = true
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

    private static func frontView(of own: UIWindow? = nil) -> UIView? {
        guard let window = own ?? MacWindow.main?.windows.first(where: \.isKeyWindow) ?? MacWindow.main?.windows.first else { return nil }
        var top = window.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top?.view
    }

    /// The page in front, as the window holds it (`MacExportCheck.snapshot`'s way), and its scale.
    /// `own`: a window other than the main one (Locate Missing Originals').
    static func drawnPage(of own: UIWindow? = nil) -> CGImage? {
        guard let view = frontView(of: own), view.bounds.width > 0 else { return nil }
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

    #if SPK_ENGINE
    static var controls: ((Bool, Bool) -> Void)?
    static var area: (() -> ExportGamutWarning.Area?)?
    static var showDifference: (() -> Void)?
    static var differenceVisible = false
    static var pick: ((URL, PrinterProof.Intent) -> Void)?
    static var state: (() -> (Bool, String?, PrinterProof.Intent, Bool))?
    static var showOriginal: ((Bool) -> Void)?

    private static func proofChecks(_ model: AppServices, _ r: MacHistoryCheck.Report, recipe: ExportRecipe,
                                    out: URL, pageWidth: CGFloat, before: CGImage?) async {
        controls?(true, false)
        let marked = await MacHistoryCheck.until(12) { area?()?.target == .sRGB }
        r.check(marked, "Proof: the viewer publishes a sampled sRGB warning")
        if let info = area?() { r.note("Source", ["preview": info.preview, "fraction": info.fraction]) }
        guard let exportView = frontView(), let warning = drawnPage() else {
            r.check(false, "Proof: missing export page")
            return
        }
        write(warning, out.appending(path: "warning.png"))
        controls?(true, true)
        let opened = await MacHistoryCheck.until(4) { pick != nil }
        r.check(opened, "Proof: printer proof opens")
        if opened {
            let icc = URL(fileURLWithPath: "/System/Library/ColorSync/Profiles/Generic CMYK Profile.icc")
            let bad = out.appending(path: "bad.icc")
            try? Data("not an ICC profile".utf8).write(to: bad)
            pick?(icc, .relative)
            let ready = await MacHistoryCheck.until(10) { state?().0 == true }
            r.check(ready, "Proof: relative printer transform")
            if ready { MacExportCheck.snapshot("relative", out: out) }
            showOriginal?(true)
            await MacMasksCheck.pause(0.2)
            r.check(state?().3 == true, "Proof: unproofed reference can be compared")
            pick?(bad, .relative)
            let failed = await MacHistoryCheck.until(5) { state?().1 == L("Cannot use this ICC profile. Choose another file.") }
            r.check(failed && state?().0 == false && state?().3 == false, "Proof: invalid selection clears previous result and comparison")
            MacExportCheck.snapshot("invalid", out: out)
            pick?(icc, .perceptual)
            let recovered = await MacHistoryCheck.until(10) { state?().0 == true && state?().2 == .perceptual }
            r.check(recovered, "Proof: replacement profile with perceptual intent recovers")
        }
        controls?(true, false)
        // The legend can appear behind the printer sheet before Catalyst has
        // removed its presentation. A fixed delay captured the sheet as ΔE00.
        let returned = await MacHistoryCheck.until(10) { pick == nil && state == nil && frontView() === exportView }
        r.check(returned, "Proof: the printer sheet closes and the export page returns")
        showDifference?()
        let measured = await MacHistoryCheck.until(12) { differenceVisible && area?() == nil && frontView() === exportView }
        r.check(measured, "Proof: ΔE00 replaces the gamut warning and publishes the legend")
        if measured, let p = drawnPage(), p.width == warning.width, p.height == warning.height {
            write(p, out.appending(path: "difference.png"))
        } else {
            r.check(false, "Proof: missing full-page ΔE00 capture")
        }
        let first = out.appending(path: "file.jpg")
        let began = MacExportCheck.pressFront(recipe: recipe)
        let ended = await MacHistoryCheck.until(60) { MacExportRun.shared.isFinished }
        if began, ended, case .saved(let second)? = MacExportRun.shared.lines.first?.state {
            let diff = MacExportCheck.pixelDifference(first, second)
            r.note("Proof export comparison", diff)
            r.check(diff["max"] as? Int == 0 && MacExportCheck.readBack(first)["profile"] as? String ==
                    MacExportCheck.readBack(second)["profile"] as? String, "Proof: overlay cannot reach delivered pixels or ICC name")
        } else { r.check(false, "Proof: export while marked") }
        controls?(false, false)
        await MacMasksCheck.pause(0.8)
        // Both viewers have already been inset by 2%. compare(preview:file:) would crop the
        // second viewer twice. Compare the actual equal-sized viewer rasters directly.
        if let before, let after = drawnPage().flatMap({ viewer(of: $0, pageWidth: pageWidth) }) {
            let end = out.appending(path: "preview-restored.png")
            write(after, end)
            let restored = MacExportCheck.pixelDifference(out.appending(path: "preview-before.png"), end)
            r.note("Restored viewer", restored)
            r.check(!differenceVisible && area?() == nil && before.width == after.width && before.height == after.height
                    && restored["max"] as? Int == 0, "Proof: clearing the overlay restores the viewer")
        } else { r.check(false, "Proof: missing restored viewer") }
        model.router.dismissAllSheets()
        do {
            guard let device = model.darkroom.device,
                  let page = try await model.darkroom.proofTransform(to: .displayP3, from: .proPhoto) else {
                r.check(false, "Proof: missing page transform")
                return
            }
            let made = try await Task.detached(priority: .utility) {
                var edit = Adjustments()
                edit.exposure = -1
                return try GamutEditedSamples.page([[0.3,0.4,0.5,1], [0.5,0.5,0.5,1]],
                    positions: [[0,0], [1,0]], size: [2,1], device: device, transform: page,
                    edit: edit, layers: nil, turns: 0)
            }.value
            r.check(made?.count == 2 && made?.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite } == true,
                    "Proof: working samples run the Metal Edit pass")
            let result = try await Task.detached(priority: .utility) { try largeSample(out) }.value
            r.note("45 MP working sample", ["ms": result.0, "samples": result.1, "fileBytes": result.2])
            r.check(result.1 == 256 * 171, "Proof: the 45 MP sample grid is bounded")
        } catch { r.check(false, "Proof: 45 MP sample \(error)") }
    }

    private nonisolated static func largeSample(_ out: URL) throws -> (Double, Int, Int64) {
        let frame = UUID(), stamp = "proof-fixture"
        let url = out.appending(path: FullRender.fileName(frame: frame, stamp: stamp))
        defer { try? FileManager.default.removeItem(at: url) }
        let width = 8256, height = 5504
        let bytes = try autoreleasepool {
            let data = [UInt16](repeating: 32768, count: width * height * 4)
            return try FullRender.write(data, rowStride: width, width: width, height: height,
                                        stamp: stamp, turnsAfter: 0, to: url)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        guard let grid = try GamutSampleGrid.workingSamples(frameID: frame, ask: .init(url: url, stamp: stamp), crop: Geometry()),
              grid.values.allSatisfy({ abs($0.x - 0.5) < 0.00001 }) else { throw CocoaError(.fileReadCorruptFile) }
        return (Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6, grid.values.count, bytes)
    }
    #endif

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
        if CommandLine.arguments.contains("--export-proof-only") {
            let stamp = page.developed?.stamp
            MacHistoryCheck.gesture(page) { $0.params.grainActive = false; $0.params.glareActive = false }
            if stamp == page.developed?.stamp { _ = await MacMasksCheck.developed(page, model, from: stamp) }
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
        #if SPK_ENGINE
        if CommandLine.arguments.contains("--export-proof-only") {
            await proofChecks(model, r, recipe: recipe, out: out, pageWidth: pageWidth, before: before)
            return
        }
        #endif
        held(r, "before the press", before, file)
        await MacMasksCheck.settle(model)
        await MacMasksCheck.pause(1.0)
        let after = drawnPage().flatMap { viewer(of: $0, pageWidth: pageWidth) }
        if let after { write(after, out.appending(path: "preview-after.png")) }
        held(r, "after the batch", after, file)
        model.router.dismissAllSheets()
        await MacMasksCheck.pause(0.8)
        r.check(!page.canvasCovered, "P: the page gone, the canvas is its own again")

        // S. A print's size and the file's resolution (DESIGN 2.5.0 §8.1), through the page's own Export.
        await sizes(model, r, frame: a, out: out)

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

    /// S: each recipe pressed into the page's own Export, and each file read back by ImageIO: its pixels the plan's
    /// (`ExportService.prepared`, the number the Size page's line says), its tag the plan's — lower than asked where
    /// the 1,200 × 800 picture is smaller than the print — and no tag with Resolution off.
    /// `--export-preview-check-break resolution` leaves the tag out of every file (2.4.2's writer): S must be red.
    private static func sizes(_ model: AppServices, _ r: MacHistoryCheck.Report, frame id: LibraryFrame.ID, out: URL) async {
        guard let frame = model.library.frame(id) else { r.check(false, "S: the photograph is there"); return }
        func inches(_ w: Double?, _ h: Double?) -> PrintSize {
            PrintSize(widthMM: w.map { $0 * PrintMeasure.mmPerInch }, heightMM: h.map { $0 * PrintMeasure.mmPerInch }, unit: .inch)
        }
        func recipe(_ format: ExportRecipe.Format, _ size: ExportRecipe.Size, ppi: Int = 300, tag: Bool = false) -> ExportRecipe {
            var x = ExportRecipe(format: format, size: size, colour: .sRGB, destination: .files)
            x.ppi = ppi
            x.tagsResolution = tag
            return x
        }
        var capped = recipe(.jpeg, .longEdge(1024), ppi: 240, tag: true)
        capped.quality = 30
        capped.jpegByteLimit = 120_000
        var refused = capped
        refused.jpegByteLimit = 1
        // (name, recipe, the tag the file must carry; nil none)
        let cases: [(String, ExportRecipe, Int?)] = [
            ("S1: JPEG, a 2 × 1.5 in print at 300 PPI", recipe(.jpeg, .print(inches(2, 1.5))), 300),
            ("S2: PNG, 8 × 6 in at 300 PPI of a 1,200 px picture", recipe(.png, .print(inches(8, 6))), 150),
            ("S3: TIFF, a 1,024 px long edge tagged 240 PPI", recipe(.tiff, .longEdge(1024), ppi: 240, tag: true), 240),
            ("S4: HEIF, 5.08 cm wide at 300 PPI", recipe(.heif, .print(PrintSize(widthMM: 50.8, unit: .cm))), 300),
            ("S5: JPEG, a 1,024 px long edge, Resolution off", recipe(.jpeg, .longEdge(1024)), nil),
            ("S6: JPEG within the byte limit", capped, 240),
            ("S7: JPEG cannot fit", refused, 240),
        ]
        for (name, x, want) in cases {
            model.settings.recipe = x
            let shown = MacExportCheck.pagesShown.count
            model.router.present(.export([id]))
            guard await MacHistoryCheck.until(30, { MacExportCheck.pagesShown.count > shown }) else {
                r.check(false, "\(name): the page opens"); continue
            }
            await MacMasksCheck.pause(0.6)
            if x == capped, let p = drawnPage() { write(p, out.appending(path: "jpeg-limit.png")) }
            let plan = model.exporter.prepared(frame, x).plan
            let words = x.size.printSize.map { ExportWords.printLine(plan, box: $0) } ?? ExportWords.prints(plan, unit: .cm)
            // The Size page as the column draws it, for a person to read (the screen is not read: no capture needs it).
            MacExportPage.sizeHook?(true)
            await MacMasksCheck.pause(0.8)
            if let p = drawnPage() { write(p, out.appending(path: "size-page-\(name.prefix(2)).png")) }
            MacExportPage.sizeHook?(false)
            await MacMasksCheck.pause(0.5)
            r.check(MacExportCheck.pressFront(recipe: x), "\(name): the page's own Export is pressed")
            _ = await MacHistoryCheck.until(5, every: 20) { MacExportRun.shared.isRunning }
            _ = await MacHistoryCheck.until(300, every: 100) { !MacExportRun.shared.isRunning }
            if x == refused {
                let reason = L(shown: ExportWriter.Failure.jpegLimit.text)
                if case .failed(let why)? = MacExportRun.shared.lines.first?.state {
                    r.check(why.contains(reason), "\(name): the row explains why it was not saved")
                } else { r.check(false, "\(name): the oversized file is refused") }
                model.router.dismissAllSheets()
                await MacMasksCheck.pause(0.6)
                continue
            }
            var read: (w: Int, h: Int, ppi: Int?)?
            if case .saved(let url)? = MacExportRun.shared.lines.first?.state,
               let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
                if let limit = x.byteLimitInEffect {
                    let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    r.check(bytes > 0 && bytes <= limit, "\(name): delivered \(bytes) bytes within \(limit)")
                }
                try? FileManager.default.copyItem(at: url, to: out.appending(path: "size-\(name.prefix(2))." + x.format.fileExtension))
                read = ((p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0, (p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0,
                        ExportWriter.resolution(p))
            }
            r.note(name, ["plan": plan.output.text, "plan_ppi": plan.resolution?.ppi ?? 0, "line": words,
                          "file": read.map { "\($0.w)x\($0.h) at \($0.ppi.map(String.init) ?? "no") PPI" } ?? "none"])
            r.check(read != nil, "\(name): the file is written")
            if let read {
                r.check(read.w == plan.output.width && read.h == plan.output.height,
                        "\(name): the file is the plan's pixels, the Size page's (\(read.w) x \(read.h), plan \(plan.output.text))")
                r.check(read.w <= frame.originalSize.width && read.h <= frame.originalSize.height, "\(name): never larger than the picture")
                r.check(read.ppi == want && plan.resolution?.ppi == want,
                        "\(name): the file carries \(want.map { "\($0) PPI" } ?? "no resolution") (read \(read.ppi.map(String.init) ?? "none"), plan \(plan.resolution?.ppi.description ?? "none"))")
            }
            model.router.dismissAllSheets()
            await MacMasksCheck.pause(0.6)
        }
    }

    /// `--export-preview-check-only-jpeg`: P and W alone (the self-test's runs of 2.4.2's two behaviours, which R cannot see).
    static var rawSkipped: Bool { CommandLine.arguments.contains("--export-preview-check-only-jpeg") }
}
#endif
