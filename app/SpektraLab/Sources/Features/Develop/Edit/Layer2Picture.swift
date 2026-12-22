//  Layer2Picture.swift — the develop page's picture with Edit's layer on it, live.
//
//  Drawn by `DevelopCanvas` where the frame carries Light, Curve or Colour: the
//  picture beneath (`base`, the develop as the page draws it anyway) and over
//  it the same picture through the page's pass (`Layer2Live.shown`), laid out
//  exactly as the develop is — so zoom, pan and the compare split need nothing
//  of their own. It tells the pass the size it draws at: the size
//  `FramePicture` decodes for the same place.
//
//  It is an ordinary image, not a Metal layer: the snapshot harness captures it
//  as it captures any page, and there a page's picture is made on the spot
//  (`Layer2Live.renderedNow`).

import SwiftUI
import UIKit

struct Layer2Picture<Base: View>: View {
    let live: Layer2Live
    /// The long edge it is drawn at, in points.
    let pointSize: CGFloat
    /// How the layer's picture fills its place: the base's own (the canvas and every viewer fit it).
    var contentMode: ContentMode = .fit
    @ViewBuilder let base: () -> Base

    @Environment(\.displayScale) private var scale
    @Environment(\.isSnapshot) private var isSnapshot
    @Environment(\.gamutProof) private var gamutProof
    /// This picture's own hold on the pass's size: the crop screen's picture closing, or a view swapped for another in
    /// either order, never takes the size from a picture still on screen (issue #123).
    @State private var holder = UUID().uuidString

    /// `FramePicture`'s size for the same place: the screen's pixels, in steps of 64.
    private var maxPixel: Int { max(64, Int((pointSize * scale / 64).rounded(.up)) * 64) }

    var body: some View {
        let px = maxPixel
        let shown = live.shown ?? (isSnapshot ? live.renderedNow(maxPixel: px) : nil)
        ZStack {
            base()
            if let shown {
                // In HDR where the page gives a look (`HDRImage`): Edit's layer on the develop,
                // lifted by the same gain a pixel as the develop under it.
                HDRImage(image: GamutProof.shared.proofed(shown, gamutProof), contentMode: contentMode,
                         live: isSnapshot ? nil : live, liveGamut: isSnapshot ? nil : gamutProof)
                    .accessibilityHidden(true)
            }
        }
        .onAppear { live.display(holder, maxPixel: px) }
        .onChange(of: px) { _, now in live.display(holder, maxPixel: now) }
        .onDisappear { live.display(holder, maxPixel: nil) }
    }
}
