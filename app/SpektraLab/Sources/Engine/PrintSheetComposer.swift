//  PrintSheetComposer.swift — a finished picture laid on its sheet, as the plan says (DESIGN 2.5.0 §8.2).
//
//  The last step of a Print Layout export but the write: the picture an ordinary export of the frame makes (its crop,
//  its turn, its film edge and date back, Edit's adjustments and layers, its watermarks: `EngineHost.deliver` made it
//  just before, at the size the sheet asks) is put on paper white at the plan's rectangles (`PrintSheetPlan`) and
//  handed to the writer (`ExportWriter`) like any picture. **It does no arithmetic of its own**: every edge is the
//  plan's.
//
//  - **Paper white is the file's white**: every channel at its top code, in the picture's own space and depth. The
//    picture's numbers are copied as they are (no colour conversion, no draw through a context) where it is already
//    the size of its place.
//  - **Scaled once, where it must be**: a picture a pixel off its place (the export's other side is rounded on its
//    own), or one with fewer pixels than its place asks (drawn at its own pixels scaled up: never rendered larger,
//    `PrintSheetPlan.effectivePPI`), is resampled by vImage's Lanczos — straight into its rectangle of the sheet where
//    the whole picture is on it (Fit), or to its whole place and then cut (Fill's overflow: one buffer more, freed
//    before the sheet is handed on).
//  - **One sheet buffer.** Measured (`tools/print_layout_selftest.swift --measure`, 2026-11-25, a 45 MP picture on
//    13 × 19 in, load ~4): at 600 PPI a 16-bit TIFF peaks 1.14 GB over the picture (the sheet's 711 MB and ImageIO's
//    encoder), a JPEG 0.57 GB; at 300 PPI 0.40 and 0.20 GB. A sheet made lazily, row by row as the encoder reads it,
//    was worse (1.75 GB at 600 PPI): ImageIO copies such a picture whole before it encodes it.
//
//  CoreGraphics and Accelerate only: the self-test composes and writes sheets with no app.

import Accelerate
import CoreGraphics
import Foundation

enum PrintSheetComposer {
    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The picture is not one the output transform makes (four channels, 8 or 16 bits).
        case picture(String)
        /// No memory for the sheet, or for the picture at its place's size.
        case memory(Int)
        /// The plan cannot be made (`PrintSheetPlan.refusal`).
        case refused(String)
        var description: String {
            switch self {
            case .picture(let why): "the picture cannot be laid on the sheet: \(why)"
            case .memory(let mb): "no \(mb) MB to lay the picture on the sheet"
            case .refused(let why): why
            }
        }
    }

    /// What making a sheet of `plan` holds beside the picture, bytes, at `bits` a channel: the sheet, Fill's whole
    /// picture where it is scaled, and the encoder's own (measured: about 0.6 of the sheet for a 16-bit TIFF, 0.3 for a
    /// JPEG). For the scheduler's price of the job (`RenderJob.sheetBytes`).
    static func bytes(_ plan: PrintSheetPlan, bits: Int) -> UInt64 {
        let bpp = UInt64(bits / 2)
        let sheet = UInt64(plan.sheet.width) * UInt64(plan.sheet.height) * bpp
        let fill = plan.picture == plan.placed ? 0 : UInt64(plan.placed.width) * UInt64(plan.placed.height) * bpp
        return sheet + sheet * (bits == 16 ? 6 : 3) / 10 + fill
    }

    #if DEBUG
    /// A check's switch (`MacPrintLayoutCheck`, `--print-layout-check-break sheet`): on, an export asked for a sheet writes
    /// its picture alone, and nothing says so.
    nonisolated(unsafe) static var dropsSheet = false
    #else
    static let dropsSheet = false
    #endif

    /// The sheet of `plan` with `picture` on it, in the picture's colour space and depth.
    static func compose(_ picture: CGImage, plan: PrintSheetPlan) throws -> CGImage {
        if let refusal = plan.refusal { throw Failure.refused(refusal.text) }
        let bits = picture.bitsPerComponent
        guard bits == 8 || bits == 16, picture.bitsPerPixel == bits * 4, let space = picture.colorSpace else {
            throw Failure.picture("\(picture.bitsPerComponent)/\(picture.bitsPerPixel) bits")
        }
        let r = plan.picture, p = plan.placed
        guard !r.isEmpty, !p.isEmpty, r.minX >= 0, r.minY >= 0, r.maxX <= plan.sheet.width, r.maxY <= plan.sheet.height else {
            throw Failure.refused(PrintSheetPlan.Refusal.noRoom.text)
        }
        // What is on the sheet is a part of the whole picture, or nothing is read: a plan that says otherwise is not made
        // (a read past the picture's rows was a bus error in the self-test's broken plan).
        guard r.minX >= p.minX, r.minY >= p.minY, r.maxX <= p.maxX, r.maxY <= p.maxY else {
            throw Failure.picture("its place on the sheet is not inside its whole rectangle")
        }
        let source = try Pixels(of: picture)
        let bpp = bits / 2
        let rowBytes = plan.sheet.width * bpp
        let bytes = rowBytes * plan.sheet.height
        guard let sheet = malloc(bytes) else { throw Failure.memory(bytes >> 20) }
        memset(sheet, 0xFF, bytes)
        func copy(from pixels: Pixels) {
            for y in r.minY..<r.maxY {
                memcpy(sheet + y * rowBytes + r.minX * bpp, pixels.base + (y - p.minY) * pixels.rowBytes + (r.minX - p.minX) * bpp, r.width * bpp)
            }
        }
        do {
            if picture.width == p.width && picture.height == p.height {
                copy(from: source)
            } else if r == p {
                // The whole picture on the sheet: scaled straight into its rectangle.
                try source.scale(into: sheet + r.minY * rowBytes + r.minX * bpp, rowBytes: rowBytes, size: r.size, bits: bits)
            } else {
                copy(from: try source.scaled(to: p.size, bits: bits))
            }
        } catch {
            free(sheet)
            throw error
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: sheet, size: bytes,
                                            releaseData: { _, data, _ in free(UnsafeMutableRawPointer(mutating: data)) }) else {
            free(sheet)
            throw Failure.memory(bytes >> 20)
        }
        let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
        guard let image = CGImage(width: plan.sheet.width, height: plan.sheet.height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
                                  bytesPerRow: rowBytes, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: order | CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure.picture("the sheet could not be made a picture")
        }
        return image
    }

    /// A picture's pixels, as rows of four channels, and what keeps them alive.
    final class Pixels: @unchecked Sendable {
        let base: UnsafeRawPointer
        let rowBytes: Int
        let width: Int
        let height: Int
        private let owner: AnyObject
        private let frees: UnsafeMutableRawPointer?

        init(of image: CGImage) throws {
            width = image.width
            height = image.height
            rowBytes = image.bytesPerRow
            frees = nil
            if let own = PictureMemory.bytes(of: image) {
                // The output transform's own buffer (or the turn's, a watermark's): read where it is, no copy.
                base = UnsafeRawPointer(own)
                owner = image
            } else {
                guard let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else {
                    throw Failure.picture("its pixels cannot be read")
                }
                base = UnsafeRawPointer(p)
                owner = data
            }
        }

        private init(base: UnsafeMutableRawPointer, rowBytes: Int, width: Int, height: Int) {
            self.base = UnsafeRawPointer(base)
            self.rowBytes = rowBytes
            self.width = width
            self.height = height
            self.owner = NSNull()
            self.frees = base
        }

        deinit { if let frees { free(frees) } }

        /// These pixels resampled to `size`, into a buffer of their own.
        func scaled(to size: PixelSize, bits: Int) throws -> Pixels {
            let rb = size.width * bits / 2
            guard let out = malloc(rb * size.height) else { throw Failure.memory((rb * size.height) >> 20) }
            do { try scale(into: out, rowBytes: rb, size: size, bits: bits) } catch { free(out); throw error }
            return Pixels(base: out, rowBytes: rb, width: size.width, height: size.height)
        }

        /// These pixels resampled to `size` (vImage's Lanczos) into `out`, rows `rowBytes` apart: a buffer of their own,
        /// or their rectangle of a sheet.
        func scale(into out: UnsafeMutableRawPointer, rowBytes rb: Int, size: PixelSize, bits: Int) throws {
            var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: base), height: vImagePixelCount(height),
                                    width: vImagePixelCount(width), rowBytes: rowBytes)
            var dst = vImage_Buffer(data: out, height: vImagePixelCount(size.height), width: vImagePixelCount(size.width), rowBytes: rb)
            let flags = vImage_Flags(kvImageHighQualityResampling)
            let rc = bits == 16 ? vImageScale_ARGB16U(&src, &dst, nil, flags) : vImageScale_ARGB8888(&src, &dst, nil, flags)
            guard rc == kvImageNoError else { throw Failure.picture("it could not be scaled to its place (\(rc))") }
        }
    }
}
