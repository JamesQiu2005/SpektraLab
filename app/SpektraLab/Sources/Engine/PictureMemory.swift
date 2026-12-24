//  PictureMemory.swift — which pictures are made over memory their maker holds, and may be written into.
//
//  A `CGImage` says nothing of its bytes: its provider may hand over the memory it was made on, or a cached copy that is
//  not to be written (measured on a Mac, 2026-11-13: a cut picture's bytes are such a copy, and writing them is a
//  fault). So the makers that own a picture's memory say so here — the output transform's buffer, Layer 2's passes and
//  its export, the host's turn — and a pass that draws into a picture in place (水印's 成片 marks, `WatermarkComposite`)
//  asks. A picture nobody spoke for is never written into: it is copied once.
//
//  Held weakly; the last few. Any thread. No dependencies, so any check that compiles a maker compiles this.

import CoreGraphics
import Foundation
import IOSurface
import Metal

enum PictureMemory {
    private final class Own {
        weak var image: CGImage?
        let bytes: UnsafeMutableRawPointer
        init(_ image: CGImage, _ bytes: UnsafeMutableRawPointer) { self.image = image; self.bytes = bytes }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var owned: [Own] = []

    /// `image` is made over `bytes`, which its maker holds for as long as it lives and which may be written.
    static func owns(_ image: CGImage, bytes: UnsafeMutableRawPointer) {
        lock.lock(); defer { lock.unlock() }
        owned.removeAll { $0.image == nil }
        owned.append(Own(image, bytes))
        if owned.count > 16 { owned.removeFirst(owned.count - 16) }
    }

    /// The picture's own bytes, where its maker said them; nil for any other picture.
    static func bytes(of image: CGImage) -> UnsafeMutableRawPointer? {
        lock.lock(); defer { lock.unlock() }
        return owned.first { $0.image === image }?.bytes
    }
}

/// **A picture the window server draws from where the GPU wrote it** (2.5.0 DESIGN §14). A page's picture is a `CGImage`
/// over a buffer of ours, and Core Animation makes a copy of such a picture for its server at the commit it first appears
/// in, the main thread waiting: 9 ms and 30 MB for every picture of a held slider, more than half the main thread's time.
/// Core Animation takes an `IOSurface` as it is. So a canvas's picture is written into one, the `CGImage` is over the
/// surface's own memory, for everything that reads pixels, and the page's layer is handed the surface (`GlassPicture`).
/// The two are drawn to the same values: Display P3 to the bit, BT.2020 PQ with a content headroom but for the sign of a
/// zero (−0 of the copy, 0 of the surface, in 1-7 channels of 1.4-11 million), at one pixel for one and scaled, by Core
/// Animation's own renderer (2026-12-22, `tools/glass_picture_check.swift`).
final class PictureSurface: @unchecked Sendable {
    let surface: IOSurface
    /// The surface's memory, for a kernel to write: RGBA, 16 bits a channel, `rowPixels` a row.
    let buffer: MTLBuffer
    let rowPixels: Int

    /// Nil where the device or the system will not have it: the caller's own buffer then, and the picture is copied as before.
    init?(_ device: MTLDevice, width: Int, height: Int) {
        guard width > 0, height > 0,
              let s = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 8, .pixelFormat: UInt32(0x6c36_3472)]),   // 'l64r'
              s.bytesPerRow % 8 == 0 else { return nil }
        let page = Int(getpagesize()), length = (s.bytesPerRow * height + page - 1) / page * page
        guard length <= max(s.allocationSize, (s.allocationSize + page - 1) / page * page),
              let b = device.makeBuffer(bytesNoCopy: s.baseAddress, length: length, options: .storageModeShared, deallocator: nil) else { return nil }
        surface = s; buffer = b; rowPixels = s.bytesPerRow / 8
    }

    /// The picture over the surface, in `space`; `headroom`: an HDR picture's content headroom.
    func image(space: CGColorSpace, headroom: Float? = nil) -> CGImage? {
        guard let words = space.copyPropertyList() else { return nil }
        surface.setAttachment(words, forKey: "IOSurfaceColorSpace")
        let held = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(dataInfo: held.toOpaque(), data: surface.baseAddress, size: surface.bytesPerRow * surface.height,
                                            releaseData: { info, _, _ in if let info { Unmanaged<PictureSurface>.fromOpaque(info).release() } })
        else { held.release(); return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue)
        guard var made = CGImage(width: surface.width, height: surface.height, bitsPerComponent: 16, bitsPerPixel: 64,
                                 bytesPerRow: surface.bytesPerRow, space: space, bitmapInfo: info, provider: provider, decode: nil,
                                 shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        if let headroom, #available(iOS 18.0, macOS 15.0, macCatalyst 18.0, *) {
            surface.setAttachment(NSNumber(value: headroom), forKey: kIOSurfaceContentHeadroom as String)
            made = CGImageCreateCopyWithContentHeadroom(headroom, made) ?? made
        }
        Self.lock.lock(); defer { Self.lock.unlock() }
        Self.made.removeAll { $0.image == nil }
        Self.made.append(Made(made, self))
        return made
    }

    private final class Made {
        weak var image: CGImage?
        /// Weak too: the image's provider is what holds the surface.
        weak var surface: PictureSurface?
        init(_ image: CGImage, _ surface: PictureSurface) { self.image = image; self.surface = surface }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var made: [Made] = []

    /// The surface `image` is over; nil for any other picture.
    static func of(_ image: CGImage) -> PictureSurface? {
        #if DEBUG
        if off { return nil }
        #endif
        lock.lock(); defer { lock.unlock() }
        return made.last { $0.image === image }?.surface
    }
    #if DEBUG
    /// `--perf-check-break copied-pictures`: every picture drawn from its `CGImage`, as before.
    nonisolated(unsafe) static var off = false
    #endif
}
