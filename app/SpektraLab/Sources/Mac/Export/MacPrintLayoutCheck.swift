//  MacPrintLayoutCheck.swift — a debug build's proof, in the running app, that Print Layout's sheet is what the preview
//  showed and what the plan says (DESIGN 2.5.0 §8.2; docs/rfc/2026-11-22-print-layout.md, Verification).
//
//      CFFIXED_USER_HOME=<scratch> SpektraLab --library real --defaults-suite <name> --import <folder> \
//          --print-layout-check <dir> [--print-layout-check-break preview|sheet|tag] [--print-layout-check-measure]
//
//  `tools/print_layout_check.sh` runs it on copies of a picture of the tree's. Nothing is posted to the window (the
//  screen may be locked): the page's own acts are called through its hooks, and the page is drawn as the window holds
//  it. Writes `<dir>/report.json`, the sheets, the previews it cut from the page, and exits 0 when every check passes.
//
//  The steps, on photographs given **a crop and a quarter turn** (the frame's geometry is what the sheet must carry):
//  A. **The preview is the file** (trap 33): unequal margins and a 4 mm border on 4 × 6 in at 300 PPI, Fit, a 16-bit
//     TIFF. The plan the preview drew is the exporter's; the file is read back by ImageIO — its pixels, its 300 PPI, its
//     profile, paper white to the pixel outside the picture's rectangle and the picture to its edges inside it — and
//     the page's drawn sheet and the file are held together cell by cell. The picture's region is held against an
//     ordinary File export of the same frame, scaled to the plan's rectangle.
//  B. **Fill, the left kept, 600 PPI, a JPEG**: the same, at the other PPI, the cut where the position says.
//  C. **A layout that cannot be made**: margins with no room left: Export refused, the reason said, every value kept.
//  D. **A picture with fewer pixels than its place** (A3+ at 300 PPI): said in danger, and the sheet still the PPI asked.
//  E. **A batch**: three pictures, one whose original is gone: its line says so and the other two are written, in order,
//     one sheet each, nothing half-written in the folder. **Stop** half way through a large one leaves no part of a file.
//  F. **The recipes**: one saved, reopened from its file as saved; the layout last exported with remembered.
//  G. **File mode untouched**: the switch back on File, its file the recipe's, no sheet, no tag.
//  M. (`--print-layout-check-measure`) 13 × 19 in at 300 and 600 PPI, TIFF and JPEG: the app's own peak footprint; the
//     script samples `footprint -p` meanwhile.
//
//  `--print-layout-check-break preview` lays the preview's picture by its own arithmetic (rounded widths from the
//  cell's corner, the border forgotten); `sheet` writes the picture without its sheet; `tag` leaves the resolution out.
//  The check must be red on each. Not in a release build.

#if DEBUG
import CoreGraphics
import Foundation
import ImageIO
import UIKit

@MainActor
enum MacPrintLayoutCheck {
    typealias State = (mode: MacExportMode, layout: PrintLayout, plan: PrintSheetPlan?, title: String, canStart: Bool)
    struct Hooks {
        var mode: (MacExportMode) -> Void
        var layout: (PrintLayout) -> Void
        var guides: (Bool) -> Void
        var focus: (Int?) -> Void
        var press: (ExportRecipe, URL?) -> Void
        var state: () -> State
    }
    private static var hooks: Hooks?

    /// The page in front's acts (`MacExportPage`).
    static func attach(mode: @escaping (MacExportMode) -> Void, layout: @escaping (PrintLayout) -> Void, guides: @escaping (Bool) -> Void,
                       focus: @escaping (Int?) -> Void, press: @escaping (ExportRecipe, URL?) -> Void, state: @escaping () -> State) {
        hooks = Hooks(mode: mode, layout: layout, guides: guides, focus: focus, press: press, state: state)
    }

    /// A check's switch: the preview lays its picture by arithmetic of its own (`--print-layout-check-break preview`).
    static var previewOwnArithmetic = false
    /// A check's switch: the grid beside the sheet at the library's browser width whatever room that leaves the sheet, as
    /// Print Layout first shipped (`--print-layout-check-break grid`).
    static var gridTakesItsWidth = false
    /// The grid beside the sheet is at its least width: the window is too narrow for both, and the sheet has what is left.
    static var gridAtItsLeast = false

    /// The cells' mean absolute difference, preview against file, in 8-bit sRGB codes a channel.
    static let codesBar = 8.0
    /// The picture's region against an ordinary export scaled to it, in codes.
    static let pictureBar = 3.0

    static func startIfAsked(model: AppServices, arguments: [String] = CommandLine.arguments) {
        guard let i = MacCheckFolder.index(of: "--print-layout-check", in: arguments) else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let out = URL(fileURLWithPath: arguments[i + 1])
        let broken = arguments.firstIndex(of: "--print-layout-check-break").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        switch broken {
        case "preview": previewOwnArithmetic = true
        case "sheet": PrintSheetComposer.dropsSheet = true
        case "tag": ExportWriter.dropsResolution = true
        case "grid": gridTakesItsWidth = true
        case nil: break
        default: print("print-layout-check: FAIL unknown --print-layout-check-break \(broken!)"); exit(2)
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            let r = MacHistoryCheck.Report()
            r.prefix = "print-layout-check"
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], !home.isEmpty {
                if let broken { r.note("broken", ["rule": broken]) }
                await run(model, r, out: out, measures: arguments.contains("--print-layout-check-measure"))
            } else {
                r.check(false, "CFFIXED_USER_HOME is set (the debug build keeps its library where the person's is): refused to run")
            }
            let report: [String: Any] = ["steps": r.steps, "failures": r.failures, "checks": r.checks, "passed": r.failures.isEmpty,
                                         "broken": broken ?? ""]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: out.appending(path: "report.json"))
            }
            print("print-layout-check: wrote \(out.appending(path: "report.json").path), \(r.checks) checks, \(r.failures.count) failures")
            model.library.flush()
            await model.macLibrary.host.shutdown()
            exit(r.failures.isEmpty ? 0 : 1)
        }
    }

    // MARK: pictures

    struct Read {
        var image: CGImage
        var ppi: Int?
        var profile: String?
        var url: URL
    }

    static func read(_ url: URL) -> Read? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return Read(image: image, ppi: ExportWriter.resolution(p), profile: p[kCGImagePropertyProfileName] as? String, url: url)
    }

    /// `image` as RGBX, 8 bits, in sRGB, at `w` × `h`.
    static func cells(_ image: CGImage, _ w: Int, _ h: Int, quality: CGInterpolationQuality = .high) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            ctx.interpolationQuality = quality
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return buf
    }

    static func meanCodes(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var d = 0.0
        for i in stride(from: 0, to: a.count, by: 4) { for k in 0..<3 { d += abs(Double(a[i + k]) - Double(b[i + k])) } }
        return d / Double(a.count / 4 * 3)
    }

    /// The file's pixels as 16-bit RGBX in its own space (an 8-bit file's codes × 257), for white to the code.
    static func pixels16(_ image: CGImage) -> [UInt16] {
        let w = image.width, h = image.height
        var out = [UInt16](repeating: 0, count: w * h * 4)
        out.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: image.colorSpace!,
                                      bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return out
    }

    /// The file held to its plan: its pixels, its tag, its profile, white outside the picture and the picture inside.
    static func heldToPlan(_ r: MacHistoryCheck.Report, _ step: String, _ file: Read, _ plan: PrintSheetPlan, profile: String, exactWhite: Bool) {
        let img = file.image
        r.check(img.width == plan.sheet.width && img.height == plan.sheet.height,
                "\(step): the file is the sheet's pixels (\(img.width) × \(img.height), plan \(plan.sheet.text))")
        r.check(file.ppi == plan.ppi, "\(step): tagged at \(plan.ppi) PPI (read \(file.ppi.map(String.init) ?? "none"))")
        r.check(file.profile == profile, "\(step): it carries the \(profile) profile (read \(file.profile ?? "none"))")
        guard img.width == plan.sheet.width, img.height == plan.sheet.height else { return }
        let px = pixels16(img), w = img.width, box = plan.picture
        func white(_ x: Int, _ y: Int, slack: Int) -> Bool {
            let i = (y * w + x) * 4
            return (0..<3).allSatisfy { Int(px[i + $0]) >= 65535 - slack }
        }
        var farthest = 0, insideWhite = 0, outside = 0
        for y in 0..<img.height {
            for x in 0..<w {
                if box.contains(x: x, y: y) {
                    let edge = x == box.minX || x == box.maxX - 1 || y == box.minY || y == box.maxY - 1
                    if edge, white(x, y, slack: 0) { insideWhite += 1 }
                } else {
                    outside += 1
                    if !white(x, y, slack: exactWhite ? 0 : 514) {
                        farthest = max(farthest, max(box.minX - x, x - (box.maxX - 1), box.minY - y, y - (box.maxY - 1)))
                    }
                }
            }
        }
        let reach = exactWhite ? 0 : 16
        r.note("\(step): the paper", ["outside_px": outside, "farthest_off_white_px": farthest, "picture_edge_white_px": insideWhite])
        r.check(farthest <= reach, "\(step): margins and border are paper white" + (exactWhite ? " to the pixel at the plan's edges" : " (JPEG: within a block of the picture)")
                + " (farthest off-white \(farthest) px)")
        r.check(insideWhite <= (box.width + box.height) / 50, "\(step): the picture reaches its rectangle's edges (\(insideWhite) white of its edge pixels)")
    }

    /// The file's picture region against an ordinary export of the frame, scaled to the plan's whole rectangle and cut.
    static func heldToOrdinary(_ r: MacHistoryCheck.Report, _ step: String, _ file: Read, ordinary: CGImage, _ plan: PrintSheetPlan, out: URL) {
        let p = plan.placed, q = plan.picture
        guard let ctx = CGContext(data: nil, width: p.width, height: p.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            r.check(false, "\(step): the ordinary export scaled to its place"); return
        }
        ctx.interpolationQuality = .high
        ctx.draw(ordinary, in: CGRect(x: 0, y: 0, width: p.width, height: p.height))
        guard let scaled = ctx.makeImage(),
              let refCut = scaled.cropping(to: CGRect(x: q.minX - p.minX, y: q.minY - p.minY, width: q.width, height: q.height)),
              let fileCut = file.image.cropping(to: CGRect(x: q.minX, y: q.minY, width: q.width, height: q.height)) else {
            r.check(false, "\(step): the regions to compare"); return
        }
        MacExportPreviewCheck.write(fileCut, out.appending(path: "\(step)-file-picture.png"))
        MacExportPreviewCheck.write(refCut, out.appending(path: "\(step)-ordinary-scaled.png"))
        let cw = 96, ch = max(8, Int(Double(cw) * Double(q.height) / Double(max(q.width, 1))))
        let codes = meanCodes(cells(fileCut, cw, ch), cells(refCut, cw, ch))
        r.note("\(step): against an ordinary export", ["codes": (codes * 100).rounded() / 100, "ordinary": "\(ordinary.width)x\(ordinary.height)",
                                                       "placed": p.size.text, "picture": q.size.text])
        r.check(codes <= pictureBar, "\(step): the picture is an ordinary export of the frame scaled to the plan's rectangle (\(String(format: "%.2f", codes)) codes, bar \(pictureBar))")
    }

    /// The page's sheet as the window draws it, cut by the preview's rectangle (1.5 % in: its hairline edge), with where
    /// the cut lies in the whole sheet's pixels.
    struct Drawn { var image: CGImage; var whole: CGSize; var inset: CGPoint }
    static func drawnSheet() -> Drawn? {
        guard let page = MacExportPreviewCheck.drawnPage() else { return nil }
        let width = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first?.bounds.width }.first ?? 0
        let rect = MacPrintSheetPreview.sheetRect
        guard rect.width > 8, width > 0 else { return nil }
        let s = CGFloat(page.width) / width
        let whole = rect.applying(CGAffineTransform(scaleX: s, y: s))
        let cut = rect.insetBy(dx: rect.width * 0.015, dy: rect.height * 0.015).applying(CGAffineTransform(scaleX: s, y: s)).integral
        guard let image = page.cropping(to: cut) else { return nil }
        return Drawn(image: image, whole: whole.size, inset: CGPoint(x: cut.minX - whole.minX, y: cut.minY - whole.minY))
    }

    /// The sheet drawn without its guides (they are never written), then the guides back.
    static func bareSheet() async -> Drawn? {
        hooks?.guides(false)
        await MacMasksCheck.pause(0.6)
        let d = drawnSheet()
        hooks?.guides(true)
        return d
    }

    /// Where `image` is not paper (any channel under 225 of 255), in its pixels; nil where it is all paper.
    static func inked(_ image: CGImage) -> CGRect? {
        let w = image.width, h = image.height
        let px = cells(image, w, h, quality: .none)
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                if px[i] < 225 || px[i + 1] < 225 || px[i + 2] < 225 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
            }
        }
        return x1 < 0 ? nil : CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// The preview's sheet and the file: the picture where the plan puts it on both, and the same cells.
    static func heldToPreview(_ r: MacHistoryCheck.Report, _ step: String, _ file: Read, preview: Drawn?, plan: PrintSheetPlan) {
        guard let preview else { r.check(false, "\(step): the page's sheet is drawn"); return }
        let img = file.image
        // Where the picture is, as a share of the sheet: on the page, in the file, in the plan.
        if let a = inked(preview.image) {
            let drawn = CGRect(x: (a.minX + preview.inset.x) / preview.whole.width, y: (a.minY + preview.inset.y) / preview.whole.height,
                               width: a.width / preview.whole.width, height: a.height / preview.whole.height)
            let p = plan.picture
            let planned = CGRect(x: Double(p.minX) / Double(plan.sheet.width), y: Double(p.minY) / Double(plan.sheet.height),
                                 width: Double(p.width) / Double(plan.sheet.width), height: Double(p.height) / Double(plan.sheet.height))
            let off = max(abs(drawn.minX - planned.minX), abs(drawn.minY - planned.minY), abs(drawn.maxX - planned.maxX), abs(drawn.maxY - planned.maxY))
            // Two of the page's pixels, as a share of the sheet drawn: what antialiasing and a point's rounding can move.
            let bar = 2.5 / Double(min(preview.whole.width, preview.whole.height))
            r.note("\(step): the picture's place", ["page": "\(drawn)", "plan": "\(planned)", "off": (off * 10000).rounded() / 10000, "bar": (bar * 10000).rounded() / 10000])
            r.check(off <= bar, "\(step): the preview puts the picture where the plan does (off by \(String(format: "%.4f", off)) of the sheet, bar \(String(format: "%.4f", bar)))")
        } else {
            r.check(false, "\(step): the preview draws a picture on its sheet")
        }
        let whole = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        guard let inner = img.cropping(to: whole.insetBy(dx: whole.width * 0.015, dy: whole.height * 0.015).integral) else { return }
        let cw = 48, ch = max(8, Int((Double(cw) * Double(inner.height) / Double(inner.width)).rounded()))
        let codes = meanCodes(cells(preview.image, cw, ch), cells(inner, cw, ch))
        r.note("\(step): the preview against the file", ["codes": (codes * 100).rounded() / 100, "cells": "\(cw)x\(ch)",
                                                          "preview": "\(preview.image.width)x\(preview.image.height)"])
        r.check(codes <= codesBar, "\(step): the preview's sheet is the file's (\(String(format: "%.2f", codes)) codes a cell, bar \(codesBar))")
    }

    // MARK: the run

    static func pageOpens(_ model: AppServices, _ ids: [UUID], _ r: MacHistoryCheck.Report, _ step: String) async -> Bool {
        // The page before is closed first, as a person closes it: the same page presented again over itself is no new page.
        // A page presented while the one before is still leaving is not shown (measured: one run in two after a batch), so
        // the router is let settle, and the page asked again if it has not come.
        var appeared = false
        for attempt in 0..<3 where !appeared {
            model.router.dismissAllSheets()
            _ = await MacHistoryCheck.until(5, every: 50) { model.router.sheets.isEmpty }
            await MacMasksCheck.pause(attempt == 0 ? 0.8 : 1.5)
            hooks = nil
            let shown = MacExportCheck.pagesShown.count
            model.router.present(.export(ids))
            appeared = await MacHistoryCheck.until(10) { MacExportCheck.pagesShown.count > shown && hooks != nil }
            if !appeared { r.note("\(step): the page did not come; asked again", ["attempt": attempt + 1]) }
        }
        r.check(appeared, "\(step): the Export page opens")
        return appeared
    }

    /// The page on Print Layout with `layout`, the preview drawn of it.
    static func lay(_ layout: PrintLayout, _ r: MacHistoryCheck.Report, _ step: String) async -> State? {
        guard let hooks else { r.check(false, "\(step): the page's hooks"); return nil }
        hooks.mode(.printLayout)
        hooks.layout(layout)
        MacPrintSheetPreview.sheetRect = .zero
        _ = await MacHistoryCheck.until(10, every: 50) { MacPrintSheetPreview.sheetRect.width > 8 && MacPrintSheetPreview.drawn == hooks.state().plan }
        await MacMasksCheck.pause(1.2)
        return hooks.state()
    }

    /// The page's Export pressed with `recipe` into `<home>/Exported`, and the batch to its end.
    static func export(_ recipe: ExportRecipe, folder: URL) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var x = recipe
        x.destination = .files
        hooks?.press(x, folder)
        _ = await MacHistoryCheck.until(5, every: 20) { MacExportRun.shared.isRunning }
        _ = await MacHistoryCheck.until(300, every: 100) { !MacExportRun.shared.isRunning }
    }

    static func saved(_ i: Int = 0) -> URL? {
        guard MacExportRun.shared.lines.indices.contains(i), case .saved(let url) = MacExportRun.shared.lines[i].state else { return nil }
        return url
    }

    static func layout(_ paper: PrintLayout.Paper, margins: PrintLayout.Margins, border: Double, placement: PrintLayout.Placement,
                       position: PrintLayout.Position = .centre, ppi: Int, unit: PrintLayout.Unit = .mm) -> PrintLayout {
        var l = PrintLayout(paper: paper, margins: margins, unit: unit)
        l.linked = margins.isEqual
        l.borderMM = border; l.placement = placement; l.position = position; l.ppi = ppi
        return l
    }

    private static func run(_ model: AppServices, _ r: MacHistoryCheck.Report, out: URL, measures: Bool) async {
        let photos = await MacHistoryCheck.photographs(model, atLeast: 3)
        guard photos.count >= 3 else { r.check(false, "three photographs imported (\(photos.count))"); return }
        if model.macLibrary.move.showsPage { model.macLibrary.move.notNow(); await MacMasksCheck.pause(1) }
        let a = photos[0].id, b = photos[1].id, c = photos[2].id
        // A crop and a quarter turn on each: the sheet carries the frame's geometry.
        for id in [a, b, c] {
            model.library.update(id) {
                $0.edit.geometry.crop = CropRect(x: 0.06, y: 0.08, width: 0.82, height: 0.78)
                $0.edit.geometry.quarterTurns = 1
            }
            model.develop(id)
        }
        _ = await MacMasksCheck.until(120, every: 100) {
            [a, b].allSatisfy { id in model.library.frame(id).map { !$0.develop.isBusy && $0.shownDevelop != nil && !model.darkroom.needsDevelop($0) } ?? false }
        }
        await MacMasksCheck.settle(model)
        model.router.toLibrary()
        await MacMasksCheck.pause(0.6)
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let fm = FileManager.default

        // The ordinary export of `a`: File mode, full size, sRGB — what the sheet's picture region is held against.
        guard await pageOpens(model, [a], r, "O") else { return }
        hooks?.mode(.file)
        var ordinaryRecipe = ExportRecipe(format: .tiff, size: .full, colour: .sRGB, destination: .files)
        ordinaryRecipe.quality = 95
        await export(ordinaryRecipe, folder: home.appending(path: "Ordinary"))
        guard let ordinaryURL = saved(), let ordinary = read(ordinaryURL) else { r.check(false, "O: the ordinary export is written"); return }
        r.check(ordinary.ppi == nil && MacExportRun.shared.layout == nil, "O: an ordinary export carries no tag and no sheet")
        r.note("O: the ordinary export", ["size": "\(ordinary.image.width)x\(ordinary.image.height)"])

        // A. Fit on 4 × 6 in at 300 PPI, unequal margins, a 4 mm border, a 16-bit TIFF.
        guard await pageOpens(model, [a], r, "A") else { return }
        var tiff = ExportRecipe(format: .tiff, size: .full, colour: .sRGB, destination: .files)
        tiff.quality = 95
        let la = layout(.in4x6, margins: .init(top: 6, left: 9, bottom: 14, right: 4), border: 4, placement: .fit, ppi: 300)
        guard let sa = await lay(la, r, "A"), let pa = sa.plan else { r.check(false, "A: the sheet is planned"); return }
        let frameA = model.library.frame(a)!
        let exporterPlan = model.exporter.sheet(frameA, tiff, layout: la).plan
        r.check(MacPrintSheetPreview.drawn == pa && pa == exporterPlan, "A: the preview draws the exporter's own plan")
        r.check(sa.title == L("Export Sheet") && sa.canStart, "A: the button is \"\(sa.title)\" and can be pressed")
        r.note("A: the plan", ["sheet": pa.sheet.text, "cell": "\(pa.cell)", "picture": "\(pa.picture)", "line": pa.pictureLine, "paper": pa.paperLine])
        if let page = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(page, out.appending(path: "A-page.png")) }
        let previewA = await bareSheet()
        if let previewA { MacExportPreviewCheck.write(previewA.image, out.appending(path: "A-preview-sheet.png")) }
        await export(tiff, folder: home.appending(path: "Sheets-A"))
        if let url = saved(), let file = read(url) {
            try? fm.copyItem(at: url, to: out.appending(path: "A-sheet.tif"))
            heldToPlan(r, "A", file, pa, profile: "sRGB IEC61966-2.1", exactWhite: true)
            heldToPreview(r, "A", file, preview: previewA, plan: pa)
            heldToOrdinary(r, "A", file, ordinary: ordinary.image, pa, out: out)
        } else { r.check(false, "A: the sheet is written (\(MacExportRun.shared.lines.first.map { "\($0.state)" } ?? "no line"))") }

        // B. Fill, the left kept, 600 PPI, a JPEG.
        guard await pageOpens(model, [a], r, "B") else { return }
        var jpeg = ExportRecipe(format: .jpeg, size: .full, colour: .sRGB, destination: .files)
        jpeg.quality = 95
        // The picture (upright after its turn) is narrower than the 5 × 7's area: Fill cuts its height, the top kept.
        let lb = layout(.in5x7, margins: .init(all: 8), border: 3, placement: .fill, position: .init(column: 1, row: 0), ppi: 600, unit: .inch)
        guard let sb = await lay(lb, r, "B"), let pb = sb.plan else { r.check(false, "B: the sheet is planned"); return }
        r.check(pb.placed.height > pb.picture.height && pb.cutLine != nil, "B: Fill cuts the picture (\(pb.cutLine ?? "nothing cut"))")
        r.check(pb.placed.minY == pb.area.minY && pb.placed.maxY > pb.area.maxY, "B: the top of the picture is kept")
        if let page = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(page, out.appending(path: "B-page.png")) }
        let previewB = await bareSheet()
        if let previewB { MacExportPreviewCheck.write(previewB.image, out.appending(path: "B-preview-sheet.png")) }
        await export(jpeg, folder: home.appending(path: "Sheets-B"))
        if let url = saved(), let file = read(url) {
            try? fm.copyItem(at: url, to: out.appending(path: "B-sheet.jpg"))
            heldToPlan(r, "B", file, pb, profile: "sRGB IEC61966-2.1", exactWhite: false)
            heldToPreview(r, "B", file, preview: previewB, plan: pb)
            heldToOrdinary(r, "B", file, ordinary: ordinary.image, pb, out: out)
        } else { r.check(false, "B: the sheet is written") }

        // C. No room: refused, said, every value kept.
        guard await pageOpens(model, [a], r, "C") else { return }
        let lc = layout(.in4x6, margins: .init(top: 10, left: 60, bottom: 10, right: 50), border: 2, placement: .fit, ppi: 300)
        if let sc = await lay(lc, r, "C") {
            r.check(!sc.canStart && sc.plan?.refusal == .noRoom, "C: margins that leave no room refuse Export (\(String(describing: sc.plan?.refusal)))")
            r.check(sc.layout.margins == lc.margins && sc.layout.borderMM == 2, "C: every value is kept (\(sc.layout.margins))")
            if let page = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(page, out.appending(path: "C-refused-page.png")) }
            let before = MacExportRun.shared.lines.count
            hooks?.press(jpeg, home.appending(path: "Sheets-C"))
            await MacMasksCheck.pause(0.5)
            r.check(!MacExportRun.shared.isRunning && MacExportRun.shared.lines.count == before, "C: a refused sheet makes nothing when pressed")
        }

        // D. A picture with fewer pixels than its place: said, and the sheet at the PPI asked.
        guard await pageOpens(model, [a], r, "D") else { return }
        let ld = layout(.a3Plus, margins: .init(all: 10), border: 0, placement: .fit, ppi: 300)
        if let sd = await lay(ld, r, "D"), let pd = sd.plan {
            r.check(pd.isShort && pd.pictureLine.contains("fewer pixels than 300 PPI"), "D: the picture's line says it has fewer pixels (\(pd.pictureLine))")
            if let page = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(page, out.appending(path: "D-short-page.png")) }
            await export(jpeg, folder: home.appending(path: "Sheets-D"))
            if let url = saved(), let file = read(url) {
                r.check(file.image.width == pd.sheet.width && file.ppi == 300, "D: the sheet is written at the PPI asked (\(file.image.width) px, \(file.ppi.map(String.init) ?? "no") PPI)")
            } else { r.check(false, "D: the sheet is written") }
        }

        // E. A batch of three, one whose original is gone; then Stop half way through a large one.
        if let gone = model.library.frame(c)?.developSource { try? fm.removeItem(at: gone) }
        guard await pageOpens(model, [a, b, c], r, "E") else { return }
        if let se = await lay(la, r, "E") {
            r.check(se.title == L("Export \(3) Sheets"), "E: the button says \"\(se.title)\"")
            // Beside the grid the sheet keeps room for its lines (2026-11-25 review: at 120 % in Chinese it had ~150 pt,
            // its paper line cut to "4…"): at least `sheetRoom`, or all the grid at its least width leaves (a window too
            // narrow for both at 120 %).
            let least = MacMetric.pt(MacExportPage.sheetRoom) - 1
            r.check(MacPrintSheetPreview.roomWidth >= least || gridAtItsLeast,
                    "E: the sheet beside the grid has room for its lines (\(Int(MacPrintSheetPreview.roomWidth)) pt, at least \(Int(least)); grid at its least: \(gridAtItsLeast))")
            if let page = MacExportPreviewCheck.drawnPage() { MacExportPreviewCheck.write(page, out.appending(path: "E-batch-page.png")) }
        }
        let folderE = home.appending(path: "Sheets-E")
        await export(jpeg, folder: folderE)
        let lines = MacExportRun.shared.lines
        r.note("E: the lines", ["lines": lines.map { "\($0.name): \($0.state)" }])
        let savedE = lines.compactMap { if case .saved(let u) = $0.state { u } else { nil } }
        r.check(savedE.count == 2 && lines.count == 3, "E: two of three sheets written (\(savedE.count))")
        r.check(lines.first { $0.frameID == c }?.problem != nil, "E: the picture whose original is gone says so on its line (\(lines.first { $0.frameID == c }?.problem ?? "nothing"))")
        let order = lines.compactMap(\.began)
        r.check(order == order.sorted() && lines.compactMap(\.frameID).prefix(2) == [a, b], "E: one picture at a time, in the page's order")
        let inE = (try? fm.contentsOfDirectory(atPath: folderE.path)) ?? []
        r.check(inE.filter { !$0.hasPrefix(".") }.count == 2 && inE.allSatisfy { !$0.hasPrefix(".") }, "E: two sheets in the folder, nothing half-written (\(inE))")
        let planB = model.library.frame(b).map { model.exporter.sheet($0, jpeg, layout: la).plan }
        if let u = lines.first(where: { $0.frameID == b }), case .saved(let url) = u.state, let f = read(url), let planB {
            r.check(f.image.width == planB.sheet.width && f.image.height == planB.sheet.height, "E: the second picture's sheet is its plan's")
        }

        guard await pageOpens(model, [a, b], r, "E stop") else { return }
        let big = layout(.in13x19, margins: .init(all: 10), border: 0, placement: .fit, ppi: 600, unit: .inch)
        _ = await lay(big, r, "E stop")
        let folderStop = home.appending(path: "Sheets-Stop")
        try? fm.createDirectory(at: folderStop, withIntermediateDirectories: true)
        hooks?.press(tiff, folderStop)
        _ = await MacHistoryCheck.until(30, every: 20) { if case .running? = MacExportRun.shared.current?.state { true } else { false } }
        MacExportRun.shared.stop()
        _ = await MacHistoryCheck.until(120, every: 100) { !MacExportRun.shared.isRunning }
        await MacMasksCheck.pause(1.0)
        let inStop = (try? fm.contentsOfDirectory(atPath: folderStop.path)) ?? []
        let whole = inStop.filter { !$0.hasPrefix(".") }.allSatisfy { name in read(folderStop.appending(path: name)) != nil }
        r.check(MacExportRun.shared.wasStopped && inStop.allSatisfy { !$0.hasPrefix(".") } && whole && inStop.count <= 1,
                "E: Stop leaves no part of a file (\(inStop), stopped \(MacExportRun.shared.wasStopped))")

        // F. The recipes: saved, reopened from the file; the last layout remembered.
        let store = model.printRecipes
        let added = store.add(lb, named: "Check sheet")
        let fileURL = ImportService.root.appendingPathComponent(PrintRecipeStore.fileName)
        let reopened = PrintRecipeStore(url: fileURL)
        r.check(added != nil && reopened.recipe(added!.id)?.layout == lb.held && reopened.recipe(added!.id)?.name == "Check sheet",
                "F: a print recipe saved is reopened from its file as saved")
        r.check(reopened.last == big.held, "F: the layout last exported with is remembered")
        r.check(reopened.recipes.prefix(3).map(\.name) == ["A4", "Letter", "8 × 10 in"], "F: the app's three come first")
        let recipes = ImportService.root.appendingPathComponent(ExportRecipeStore.fileName)
        let kept = (try? Data(contentsOf: recipes)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        r.check(!kept.contains("margins_mm") && !kept.contains("layout"), "F: nothing of a sheet is in the export recipes' file")

        // G. File mode untouched.
        guard await pageOpens(model, [a], r, "G") else { return }
        hooks?.mode(.file)
        await MacMasksCheck.pause(0.6)
        let sg = hooks?.state()
        r.check(sg?.mode == .file && sg?.title.contains("Sheet") == false, "G: on File the button is File's (\(sg?.title ?? "-"))")
        let small = ExportRecipe(format: .jpeg, size: .longEdge(512), colour: .sRGB, destination: .files)
        await export(small, folder: home.appending(path: "File-G"))
        if let url = saved(), let file = read(url) {
            r.check(max(file.image.width, file.image.height) == 512 && file.ppi == nil && MacExportRun.shared.layout == nil,
                    "G: File writes the recipe's picture, no sheet, no tag (\(file.image.width) × \(file.image.height))")
        } else { r.check(false, "G: File's file is written") }

        // M. The largest sheets, measured.
        if measures { await measure(model, r, a: a) }
        model.router.dismissAllSheets()
    }

    // MARK: M

    static func footprint() -> (now: Int64, peak: Int64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return kr == KERN_SUCCESS ? (Int64(info.phys_footprint), Int64(info.ledger_phys_footprint_peak)) : (0, 0)
    }

    static func measure(_ model: AppServices, _ r: MacHistoryCheck.Report, a: UUID) async {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        for (format, ppi) in [(ExportRecipe.Format.tiff, 300), (.tiff, 600), (.jpeg, 300), (.jpeg, 600)] {
            guard await pageOpens(model, [a], r, "M") else { return }
            let l = layout(.in13x19, margins: .init(all: 10), border: 0, placement: .fit, ppi: ppi, unit: .inch)
            _ = await lay(l, r, "M")
            await MacMasksCheck.settle(model)
            let before = footprint().now
            var most = before
            print("print-layout-check: MEASURE begin \(format.rawValue) \(ppi)")
            let x = ExportRecipe(format: format, size: .full, colour: .sRGB, destination: .files)
            let watcher = Task { @MainActor in
                while !Task.isCancelled { most = max(most, footprint().now); try? await Task.sleep(for: .milliseconds(20)) }
            }
            let began = Date()
            await export(x, folder: home.appending(path: "Measure"))
            watcher.cancel()
            print("print-layout-check: MEASURE end \(format.rawValue) \(ppi)")
            let ok = saved() != nil
            r.note("M: 13 × 19 in at \(ppi) PPI, \(format.rawValue)", ["written": ok, "s": (Date().timeIntervalSince(began) * 10).rounded() / 10,
                                                                      "footprint_before_mb": before >> 20, "footprint_most_mb": most >> 20,
                                                                      "ledger_peak_mb": footprint().peak >> 20])
            r.check(ok, "M: 13 × 19 in at \(ppi) PPI in \(format.rawValue) is written")
            if let url = saved() { try? FileManager.default.removeItem(at: url) }
        }
    }
}
#endif
