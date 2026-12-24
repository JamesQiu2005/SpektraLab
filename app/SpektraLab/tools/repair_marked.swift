// repair_marked.swift -- a photograph with one marked patch, for tools/repair_check.sh's part 3 (`MacRepairPlaceCheck`):
// soft grey ground of 3000 x 2000 with a red disc of radius 75 px at (0.62, 0.36), and inside it a blue dot of radius 9 px,
// 13 px right of and 9 above the disc's middle. A clone of 36 px taken from the disc's middle is then a red disc of its own
// size with the dot where the donor has it: where its edge is says where the clone is, where its dot is says what it copied.
//
//     swiftc -O tools/repair_marked.swift -o OUT/marked && OUT/marked OUT.tif [OUT.jpg]
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 2 else { print("usage: marked OUT.tif [OUT.jpg]"); exit(2) }
let w = 3000, h = 2000
var out = [UInt16](repeating: 65535, count: w * h * 4)
func encoded(_ v: Double) -> UInt16 {
    let v = min(max(v, 0), 1), e = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    return UInt16((e * 65535).rounded())
}
for y in 0..<h { for x in 0..<w {
    let u = Double(x) + 0.5, v = Double(y) + 0.5
    let g = 0.24 + 0.012 * sin(u / 210) + 0.012 * cos(v / 170)
    func inside(_ cx: Double, _ cy: Double, _ r: Double) -> Double { min(max(r - hypot(u - cx, v - cy) + 0.5, 0), 1) }
    let disc = inside(1860, 720, 75), dot = inside(1873, 711, 9)
    var c = [g, g, g]
    for (i, r) in [0.62, 0.06, 0.05].enumerated() { c[i] = c[i] * (1 - disc) + r * disc }
    for (i, b) in [0.05, 0.09, 0.8].enumerated() { c[i] = c[i] * (1 - dot) + b * dot }
    for i in 0..<3 { out[(y * w + x) * 4 + i] = encoded(c[i]) }
} }
let image = out.withUnsafeMutableBytes { raw in
    CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)!.makeImage()!
}
for (path, type) in zip(args.dropFirst(), [UTType.tiff, UTType.jpeg]) {
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.98] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { exit(1) }
}
print("marked: \(w) x \(h)")
