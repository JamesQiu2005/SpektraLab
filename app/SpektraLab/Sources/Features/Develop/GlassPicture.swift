//  GlassPicture.swift — a page's picture handed to its layer where the GPU wrote it (2.5.0 DESIGN §14).
//
//  A picture over an `IOSurface` (`PictureSurface`) is the contents of a layer of its own, and Core Animation copies
//  nothing. Any other picture — a file's, a snapshot's, one the host turned — is SwiftUI's `Image`, as it always was: the
//  same pixels, by the slower way. Laid out as `Image(...).resizable()` is; nothing else on the page can tell.
//
//  **Under a held slider the picture does not go through SwiftUI at all** (2026-12-23, DESIGN §14). A picture published is
//  an update of the window's whole view graph, 15-25 ms of the main thread, where the engine makes one in 2-10 ms: the page
//  showed one every 34 ms whatever the engine took. The canvas's layer (`CanvasPictures.glass`) is handed each picture as
//  it lands (`GlassView.present`), and SwiftUI is told of the last one at the lift (`OpenFrameSession.landed`).

import SwiftUI
import UIKit

struct GlassPicture: View {
    let image: CGImage
    /// An HDR rendition: shown with what headroom the screen has.
    var high = false
    /// Nil stretches the picture to the frame it is given.
    var contentMode: ContentMode? = nil
    /// The canvas whose develop this is: its layer takes the pictures of a held slider as they land.
    var taker: CanvasPictures? = nil
    @Environment(\.isSnapshot) private var isSnapshot

    var body: some View {
        if !isSnapshot, let s = PictureSurface.of(image) {
            let layer = GlassLayer(picture: s, image: image, high: high, taker: taker).allowsHitTesting(false).accessibilityHidden(true)
            if let contentMode {
                layer.aspectRatio(CGFloat(image.width) / CGFloat(max(image.height, 1)), contentMode: contentMode)
            } else {
                layer
            }
        } else {
            let i = Image(decorative: image, scale: 1).resizable()
            Group { if let contentMode { i.aspectRatio(contentMode: contentMode) } else { i } }
                .allowedDynamicRange(high ? .high : .standard)
        }
    }
}

private struct GlassLayer: UIViewRepresentable {
    let picture: PictureSurface
    /// Held while the layer shows it: the surface is the picture's.
    let image: CGImage
    let high: Bool
    let taker: CanvasPictures?

    func makeUIView(context: Context) -> GlassView {
        let v = GlassView()
        v.isUserInteractionEnabled = false
        v.isOpaque = true
        v.show(picture, image, high: high)
        taker?.glass = v
        return v
    }
    func updateUIView(_ v: GlassView, context: Context) {
        v.show(picture, image, high: high)
        if let taker, taker.glass !== v { taker.glass = v }
    }
}

final class GlassView: UIView {
    /// What SwiftUI last gave it. Its giving the same again (any update of the page) changes nothing here, so a picture
    /// presented since stays.
    private var given: CGImage?
    /// The picture on the layer, held while it is: the surface is the picture's.
    private var image: CGImage?
    private var high = false

    func show(_ picture: PictureSurface, _ image: CGImage, high: Bool) {
        guard image !== given else { return }
        given = image
        put(picture, image, high: high)
    }

    /// A held slider's picture, straight to the layer. False, and nothing done, where this layer cannot stand for it: it is
    /// not on screen, it shows an HDR rendition, or the picture is no surface or of another size (SwiftUI lays that out).
    func present(_ next: CGImage) -> Bool {
        guard window != nil, !high, let image, image.width == next.width, image.height == next.height,
              let picture = PictureSurface.of(next) else { return false }
        put(picture, next, high: false)
        return true
    }

    private func put(_ picture: PictureSurface, _ image: CGImage, high: Bool) {
        self.image = image
        self.high = high
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contentsGravity = .resize
        if #available(iOS 26.0, macCatalyst 26.0, *) {
            layer.preferredDynamicRange = high ? .high : .standard
            layer.contentsHeadroom = high ? CGFloat(image.contentHeadroom) : 0
        } else if #available(iOS 17.0, macCatalyst 17.0, *) {
            layer.wantsExtendedDynamicRangeContent = high
        }
        layer.contents = picture.surface
        CATransaction.commit()
    }
}
