#if DEBUG
import Foundation
import UIKit

extension MacEditRefreshCheck {
    // SPK_LUT_THUMBNAIL_CHECK=1 bash tools/edit_refresh_check.sh --out /absolute/path
    // A real page in the check's isolated home, two in-memory synthetic tables.
    // Compare all 16-bit pixels to the existing normal pass on the same source.
    static func checkLUTThumbnails(_ page: OpenFrameSession, _ report: MacHistoryCheck.Report) async {
        if page.edit.hdr { page.switchHDR(false) }
        let registry = LUTRegistry.shared
        let chosen = registry.register(.made(size: 3) { SIMD3($0.z, $0.x, $0.y) }, encoding: .displayP3)
        let table = CubeLUT.made(size: 3) { SIMD3(1 - $0.x, $0.y * 0.6, $0.z * 0.85) }
        let id = registry.register(table, encoding: .displayP3)
        defer {
            registry.remove(chosen)
            registry.remove(id)
            LUTThumbnailRenderer.shared.clear()
        }
        var asset = LUTAsset(id: id, name: "Preview", size: 3, encoding: .displayP3)
        page.changeEdit {
            $0.enabled = true
            $0.exposure = 0.35
            $0.lut = LUTReference(id: chosen, name: "Selected", intensity: 42)
        }
        guard await MacHistoryCheck.until(60, every: 100, {
            !page.isCatchingUp && page.layer2.shownAdjustments == page.shownAdjustments && page.layer2.shown != nil
        }), let input = LUTThumbnailInput(session: page, asset: asset), let shown = page.layer2.shown else {
            report.check(false, "LUT thumbnail: source develops with an existing table"); return
        }
        let edit = page.edit
        let renderer = LUTThumbnailRenderer.shared
        guard let preview = await renderer.image(input), let repeatImage = await renderer.image(input) else {
            report.check(false, "LUT thumbnail: candidate available"); return
        }
        report.check(preview === repeatImage && max(preview.width, preview.height) <= LUTThumbnailRenderer.edge,
                     "LUT thumbnail: second request reuses bounded image")
        report.check(edit == page.edit && page.layer2.shown === shown, "LUT thumbnail: preview never replaces the live pass")
        let direct = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let engine = Layer2Renderer.shared,
                  let image = Layer2Work.image(of: input.picture, maxPixel: LUTThumbnailRenderer.edge),
                  let source = try? engine.source(image, maxPixel: LUTThumbnailRenderer.edge),
                  input.layers == nil, input.marks == nil, input.key.crop.isIdentity else { return nil }
            var expected = edit.adjustments
            expected.lut = LUTReference(id: id, name: "Preview", intensity: 42)
            return try? engine.image(source, expected).0
        }.value
        guard let direct, let expected = direct.dataProvider?.data, let actual = preview.dataProvider?.data else {
            report.check(false, "LUT thumbnail: reference pass produced comparable pixels"); return
        }
        report.check(direct.width == preview.width && direct.height == preview.height && CFEqual(expected, actual),
                     "LUT thumbnail: all pixels match a single replacement at 42 percent")
        asset.encoding = .rec709
        registry.register(table, encoding: asset.encoding)
        guard let other = LUTThumbnailInput(session: page, asset: asset),
              let encoded = await renderer.image(other)?.dataProvider?.data else {
            report.check(false, "LUT thumbnail: Rec. 709 rendition"); return
        }
        report.check(!CFEqual(actual, encoded), "LUT thumbnail: same table in a different encoding rerenders")
        page.changeEdit { $0.lut?.on = false }
        guard let bypass = LUTThumbnailInput(session: page, asset: asset),
              let full = await renderer.image(bypass)?.dataProvider?.data else {
            report.check(false, "LUT thumbnail: bypass still previews"); return
        }
        report.check(!CFEqual(full, encoded) && page.edit.adjustments.lut?.on == false,
                     "LUT thumbnail: bypass auditions at full strength with the switch still off")
        registry.remove(id)
        report.check(await renderer.image(bypass) == nil, "LUT thumbnail: unavailable candidate cannot reuse a stale tile")
    }
}
#endif
