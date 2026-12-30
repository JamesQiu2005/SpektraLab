#if DEBUG
import Foundation
import UIKit

extension OpenFrameSession {
    /// With --lut-grid-pointer before the direct dwell probes. Do not
    /// activate a window or substitute a controller call for a missed move.
    func verifyLUTPointerForCheck(_ asset: LUTAsset) async -> String? {
        let args = CommandLine.arguments
        guard args.contains("--lut-grid-pointer"), args.contains("--lut-grid-hover"),
              args.contains("--defaults-suite"),
              Bundle.main.bundleIdentifier?.hasPrefix("com.spektralab.mac.check.") == true,
              let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("lut-check-home.") else {
            return "UNREACHED isolated pointer check only"
        }
        guard let window = MacHIDPost.window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive else {
            return "UNREACHED inspector requires its own active key window"
        }
        func marker(_ view: UIView) -> LUTPhotoBounds? {
            guard !view.isHidden, view.alpha > 0 else { return nil }
            if let photo = view as? LUTPhotoBounds, photo.assetID == asset.id,
               photo.bounds.width > 60, photo.bounds.height > 35 { return photo }
            for child in view.subviews {
                if let photo = marker(child) { return photo }
            }
            return nil
        }
        try? await Task.sleep(for: .milliseconds(750))
        guard let photo = marker(window) else { return "UNREACHED no mounted LUT photo" }
        let rect = photo.convert(photo.bounds, to: window)
        var ancestor = photo.superview
        while let view = ancestor {
            if view.clipsToBounds && !view.convert(view.bounds, to: window).insetBy(dx: -1, dy: -1).contains(rect) {
                return "UNREACHED LUT photo clipped: \(rect) in \(type(of: view)) \(view.convert(view.bounds, to: window))"
            }
            ancestor = view.superview
        }
        let saved = edit
        let hits = photo.hoverCount, swift = photo.swiftUIHits, moves = lutAudition.pointerMoves
        func trace() -> String {
            let host = MacDisplay.nsWindow(for: window)
            let number = (host?.value(forKey: "windowNumber") as? NSNumber)?.intValue ?? -1
            let nativeKey = (host?.value(forKey: "isKeyWindow") as? Bool) == true
            let point = lutAudition.lastPoint.map(MacHIDPost.f) ?? "none"
            return "window=\(number) nativeKey=\(nativeKey) photo=\(rect) localMoves=\(lutAudition.pointerMoves - moves) last=\(point) route=\(lutAudition.lastRoute) nativeHits=\(photo.hoverCount - hits) swiftUI=\(photo.swiftUIHits - swift)"
        }
        let owner = MacHIDPost.frontmost()
        guard owner > 0 else { return "UNREACHED cannot check owner" }
        defer {
            lutAudition.focusFixture = nil
            cancelLUTAudition()
        }
        // Two distinct checks. --lut-grid-pointer needs genuine native
        // focus. The opt-in fixture first verifies inactive rejection and
        // then isolates the event path below the focus policy. The event
        // itself always comes through the application-local AppKit queue.
        if args.contains("--lut-grid-focus-fixture") {
            guard owner != Int(getpid()), let host = MacDisplay.nsWindow(for: window),
                  host.value(forKey: "isKeyWindow") as? Bool == false,
                  await MacHIDPost.hover(CGPoint(x: rect.midX, y: rect.midY)),
                  await MacHistoryCheck.until(1, { self.lutAudition.pointerMoves > moves }),
                  lutAudition.lastRoute == "native window not key",
                  photo.hoverCount == hits, auditionedLUTID == nil, displayedLUTAuditionID == nil else {
                return "inactive copy did not reject the hover " + trace()
            }
            print("lut-pointer: inactive " + trace())
            lutAudition.focusFixture = host
        }
        guard MacHIDPost.window === window, window.isKeyWindow,
              await MacHIDPost.hover(CGPoint(x: rect.midX, y: rect.midY)),
              await MacHistoryCheck.until(1, { photo.hoverCount > hits }) else {
            return "UNREACHED no local mouseMoved on the photo " + trace()
        }
        guard await MacHistoryCheck.until(6, {
            self.auditionedLUTID == asset.id && self.displayedLUTAuditionID == asset.id
        }) else { return "local photo hover did not mount the preview " + trace() }
        guard LUTToolShown.auditionBadge == asset.id else { return "missing preview badge " + trace() }
        MacWindowCapture.capture(named: "lut-pointer-preview")
        print("lut-pointer: mounted " + trace())
        let stars = photo.starHits
        let star = photo.convert(CGPoint(x: photo.bounds.maxX - 14, y: photo.bounds.minY + 14), to: window)
        guard MacHIDPost.window === window, window.isKeyWindow, photo.window === window,
              photo.convert(photo.bounds, to: window) == rect,
              await MacHIDPost.hover(star),
              await MacHistoryCheck.until(1, { photo.starHits > stars }) else {
            return "UNREACHED no local mouseMoved on the star " + trace()
        }
        guard await MacHistoryCheck.until(2, {
            self.auditionedLUTID == nil && self.displayedLUTAuditionID == nil
        }) else { return "hovering the star left the preview on the canvas" }
        try? await Task.sleep(for: .milliseconds(450))
        guard MacHIDPost.frontmost() == owner else { return "UNREACHED foreground changed during hover" }
        MacWindowCapture.capture(named: "lut-pointer-star")
        print("lut-pointer: star " + trace() + " foreground unchanged")
        guard LUTToolShown.visibleStars.contains(asset.id) else {
            return "star rejected audition but its button is invisible " + trace()
        }
        if args.contains("--lut-grid-star-click") {
            guard let current = LUTLibrary.shared.asset(asset.id),
                  MacHIDPost.window === window, window.isKeyWindow,
                  photo.convert(photo.bounds, to: window) == rect,
                  await MacHIDPost.drag(star, star, steps: 1, hold: 0.08),
                  await MacHistoryCheck.until(3, { LUTLibrary.shared.asset(asset.id)?.favorite == !current.favorite }),
                  MacHIDPost.frontmost() == owner else {
                return "UNREACHED local click did not change the favorite " + trace()
            }
            guard edit == saved, auditionedLUTID == nil, displayedLUTAuditionID == nil else {
                return "favorite also applied the LUT"
            }
            print("lut-pointer: clicked favorite without moving system cursor")
            MacWindowCapture.capture(named: "lut-pointer-favorite")
            let centre = CGPoint(x: rect.midX, y: rect.midY)
            guard MacHIDPost.window === window, window.isKeyWindow,
                  photo.window === window, photo.convert(photo.bounds, to: window) == rect,
                  await MacHIDPost.hover(centre),
                  await MacHistoryCheck.until(6, { self.displayedLUTAuditionID == asset.id }),
                  await MacHIDPost.drag(centre, centre, steps: 1, hold: 0.08),
                  await MacHistoryCheck.until(3, {
                      self.edit.adjustments.lut?.id == asset.id && self.displayedLUTAuditionID == nil
                  }), MacHIDPost.frontmost() == owner else {
                return "UNREACHED local click did not apply this tile " + trace()
            }
            MacWindowCapture.capture(named: "lut-pointer-applied")
            undo()
            guard await MacHistoryCheck.until(3, { self.edit == saved && self.displayedLUTAuditionID == nil }),
                  LUTLibrary.shared.asset(asset.id)?.favorite == !current.favorite else {
                return "one undo must restore the picture and keep the favorite"
            }
            print("lut-pointer: photo applied once, one undo restored edit, favorite kept")
        }
        guard edit == saved, auditionedLUTID == nil, displayedLUTAuditionID == nil else {
            return "pointer left an audition or a change after the check"
        }
        return nil
    }

    /// The final stage of --lut-grid-hover. Only the isolated fixture may
    /// actually apply a candidate in order to compare the two surfaces.
    func verifyLUTAuditionForCheck(_ asset: LUTAsset, model: AppServices) async -> String? {
        #if SPK_ENGINE
        guard CommandLine.arguments.contains("--lut-grid-hover"),
              let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], !home.isEmpty,
              URL(fileURLWithPath: home).lastPathComponent.hasPrefix("lut-check-home."), CommandLine.arguments.contains("--defaults-suite") else { return "isolated --lut-grid-hover only" }
        guard let png = MacWatermarkCheck.markPNG(),
              case .success(let added) = await model.watermarks.add(png, name: "Hover sample") else {
            return "cannot prepare temporary mark"
        }
        let original = edit
        defer {
            cancelLUTAudition()
            change { $0 = original }
        }
        let mark = WatermarkPlacement(mark: added.mark.id, anchor: .br, dx: 0.09, dy: 0.12, size: 0.17, rotation: 0.2)
        var ramp = LocalLayer(name: "Hover sample", stage: .finished,
                              parts: [.linear(MaskLinear(a: MaskPoint(0.2, 0.7), b: MaskPoint(0.75, 0.25)))])
        ramp.finished?.exposure = -1.4
        change {
            $0.printCrop.crop = CropRect(x: 0.12, y: 0.11, width: 0.7, height: 0.72)
            $0.printCrop.quarterTurns = 1
            $0.watermarks = [mark]
            $0.layers = LocalLayers(items: [ramp])
        }
        guard await MacHistoryCheck.until(20, {
            self.layer2.finishedImage != nil && !self.isCatchingUp && self.layer2.layers?.layers.count == 1 &&
                self.layer2.marks?.marks.placements.count == 1 && DevelopCanvas.probe?.atRest == true &&
                DevelopCanvas.probe?.frame == self.frameID
        }) else { return "cannot settle turned crop with a local layer and a mark" }
        let before = edit
        try? await Task.sleep(for: .milliseconds(500))
        requestLUTAuditionForCheck(asset)
        guard await MacHistoryCheck.until(10, { self.displayedLUTAuditionID == asset.id }),
              let mounted = lutAudition.mounted, before == edit,
              let seen = DevelopCanvas.seen, seen.frame == frameID, let clock = seen.clock else {
            return "candidate not mounted on its own unchanged page"
        }
        let start = clock.now
        clock.go(to: CanvasViewport(zoom: start.zoom + 0.15), nil, about: .zero, in: seen.room)
        await DevelopCanvas.landed()
        let restored = await MacHistoryCheck.until(4, { self.displayedLUTAuditionID == nil && self.auditionedLUTID == nil })
        let changed = clock.now.zoom != start.zoom
        clock.go(to: start, nil, about: .zero, in: seen.room)
        await DevelopCanvas.landed()
        guard restored && changed else { return "a zoom retained a stale preview or did not move" }
        guard await MacHistoryCheck.until(10, { self.layer2.finishedImage != nil && self.edit == before }) else {
            return "zoom did not return to the original view"
        }
        let old = layer2.finishedImage
        chooseLUT(asset)
        guard await MacHistoryCheck.until(10, {
            self.layer2.finishedImage != nil && self.layer2.finishedImage !== old &&
                self.layer2.shownAdjustments?.lut?.id == asset.id
        }), let actual = layer2.finishedImage,
              actual.width == mounted.image.width, actual.height == mounted.image.height,
              before.printCrop == edit.printCrop, edit.printCrop.quarterTurns == 1,
              before.watermarks == edit.watermarks, before.layers == edit.layers,
              let a = mounted.image.dataProvider?.data, let b = actual.dataProvider?.data,
              CFEqual(a, b) else { return "hover differs from applied Layer 2 pixels or geometry" }
        return nil
        #else
        return "requires the native engine"
        #endif
    }
}
#endif
