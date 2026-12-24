// glass_picture_check.swift -- a page's picture handed to its layer as a surface (`PictureSurface`) is drawn to the same
// values as the `CGImage` it is over: Core Animation's own renderer, each into a half-float texture, every channel compared.
// As numbers, not as bits: in PQ a few channels in a million are −0 from the copy and 0 from the surface.
//
//   tools/gate.py selftest --only glass_picture_check        (/ its binary with --break: the surface's space named wrong, red)
//
// The two pictures the canvas shows, each as the page's layer is set for it (`GlassPicture`): Display P3 as the output
// transform, Edit and the zoom's detail write it, `preferredDynamicRange` standard; and Enable HDR's display pass, in the
// colour space the app writes (`HDRRendition.hdrSpace`, UIKit's own HDR form, taken from the app's source), its content headroom
// on the picture, on the surface and as the layer's `contentsHeadroom`, `preferredDynamicRange` high. (Until 2026-12-23 it
// compared the system's plain PQ space on a layer with `wantsExtendedDynamicRangeContent`, which the app does not use here; that case
// stays, for the systems before 26.) At one pixel for one, smaller and larger.
import CoreGraphics
import Foundation
import IOSurface
import Metal
import QuartzCore
import SwiftUI

extension Color { init(hexString: String) { self = .gray } }

@main struct Check {
    static func main() {
        let broken = CommandLine.arguments.contains("--break")
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { print("no Metal device"); exit(2) }
        let w = 1203, h = 801, p3 = CGColorSpace(name: CGColorSpace.displayP3)!, pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        func drawn(_ contents: Any, _ scale: Double, high: Bool, headroom: Float?, app: Bool) -> [UInt16] {
            let W = Int(Double(w) * scale), H = Int(Double(h) * scale)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
            let t = device.makeTexture(descriptor: d)!, l = CALayer()
            l.frame = CGRect(x: 0, y: 0, width: W, height: H); l.contentsGravity = .resize; l.contents = contents
            if app, #available(macOS 26.0, *) {
                l.preferredDynamicRange = high ? .high : .standard
                l.contentsHeadroom = CGFloat(headroom ?? 0)
            } else { l.wantsExtendedDynamicRangeContent = high }
            let r = CARenderer(mtlTexture: t, options: [kCARendererColorSpace: high ? linear : p3, kCARendererMetalCommandQueue: queue])
            r.layer = l; r.bounds = l.frame
            CATransaction.flush(); r.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil); r.addUpdate(r.bounds); r.render(); r.endFrame()
            let c = queue.makeCommandBuffer()!; c.commit(); c.waitUntilCompleted()
            var out = [UInt16](repeating: 0, count: W * H * 4)
            t.getBytes(&out, bytesPerRow: W * 8, from: MTLRegionMake2D(0, 0, W, H), mipmapLevel: 0)
            return out
        }
        var failures = 0
        guard let own = HDRRendition.hdrSpace else { print("FAIL no HDR space of the app's"); exit(1) }
        for (name, space, head, app) in [("Display P3, as the app", p3, nil, true), ("Display P3", p3, nil, false), ("the app's HDR, headroom 1.2", own, 1.2, true),
                                         ("the app's HDR, headroom 4", own, 4, true), ("the app's HDR, headroom 12", own, 12, true),
                                         ("PQ before 26, headroom 4", pq, 4, false)] as [(String, CGColorSpace, Float?, Bool)] {
            guard let s = PictureSurface(device, width: w, height: h) else { print("FAIL no surface"); exit(1) }
            let px = s.buffer.contents().assumingMemoryBound(to: UInt16.self), top = head == nil ? 65535 : 50000
            for y in 0..<h { for x in 0..<w {
                let p = px + (y * s.rowPixels + x) * 4
                p[0] = UInt16(x * top / w); p[1] = UInt16((x * 7919 + y * 104729) % (top + 1)); p[2] = UInt16(y * top / h); p[3] = 65535
            } }
            guard let image = s.image(space: space, headroom: head), PictureSurface.of(image) === s else { print("FAIL no picture"); exit(1) }
            if broken { s.surface.setAttachment(CGColorSpace(name: CGColorSpace.sRGB)!.copyPropertyList()!, forKey: "IOSurfaceColorSpace") }
            for scale in [1.0, 0.61, 1.7] {
                let a = drawn(image, scale, high: head != nil, headroom: head, app: app), b = drawn(s.surface, scale, high: head != nil, headroom: head, app: app)
                let differ = zip(a, b).reduce(0) { $0 + (Float16(bitPattern: $1.0) == Float16(bitPattern: $1.1) ? 0 : 1) }, some = a.contains { $0 != a[0] }
                if differ > 0 || !some { failures += 1 }
                print("\(differ == 0 && some ? "ok   " : "FAIL ") \(name) at \(scale): \(differ) of \(a.count) channels differ")
            }
        }
        print("glass_picture_check: \(failures) failed"); exit(failures == 0 ? 0 : 1)
    }
}
