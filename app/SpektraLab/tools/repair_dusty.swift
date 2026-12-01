// repair_dusty.swift -- a photograph with dust and scratches of known place, for tools/repair_check.sh: the repository's
// SampleSources/scene_raw_srgb.jpg enlarged three times (2199 x 3300), with defocused dust spots laid in its light (dark,
// 30-60 % of it; a few bright, as dust on a scan's print) and three thin scratches, written as a 16-bit TIFF, and where
// each defect is (S, normalised) as JSON beside it.
//
//     swiftc -O tools/repair_dusty.swift -o OUT/dusty && OUT/dusty IN.jpg OUT.tif OUT.json
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 4, let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(s, 0, nil) else { print("usage: dusty IN.jpg OUT.tif OUT.json"); exit(2) }
let w = img.width * 3, h = img.height * 3
let space = CGColorSpace(name: CGColorSpace.linearSRGB)!
var px = [Float](repeating: 0, count: w * h * 4)
px.withUnsafeMutableBytes { raw in
    let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
}
var state: UInt64 = 2026
func rnd() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 11) / Double(1 << 53) }
func lum(_ x: Int, _ y: Int) -> Float { let i = (y * w + x) * 4; return 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2] }
/// Plain ground: the spread of ln luminance round (x, y) within r.
func plain(_ x: Int, _ y: Int, _ r: Int) -> Bool {
    var v: [Double] = []
    for yy in max(0, y - r)..<min(h, y + r) { for xx in max(0, x - r)..<min(w, x + r) { v.append(Double(log(max(lum(xx, yy), 0) + 1e-4))) } }
    let m = v.reduce(0, +) / Double(v.count)
    return (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot() < 0.04 && m > log(0.02)
}
var spots: [[String: Double]] = []
var tries = 0
while spots.count < 24, tries < 20000 {
    tries += 1
    let x = Int(40 + rnd() * Double(w - 80)), y = Int(40 + rnd() * Double(h - 80))
    let r = 5 + 9 * rnd()
    guard plain(x, y, Int(3 * r)), !spots.contains(where: { hypot($0["x"]! * Double(w) - Double(x), $0["y"]! * Double(h) - Double(y)) < 60 }) else { continue }
    let bright = spots.count % 6 == 5
    let gain = Float(bright ? 1.8 : 0.3 + 0.3 * rnd())
    for yy in (y - Int(2 * r))...(y + Int(2 * r)) { for xx in (x - Int(2 * r))...(x + Int(2 * r)) {
        let d = hypot(Double(xx - x), Double(yy - y))
        let u = min(max((d - 0.5 * r) / (0.6 * r), 0), 1)
        let t = Float(1 - u * u * (3 - 2 * u))
        guard t > 0 else { continue }
        for c in 0..<3 { px[(yy * w + xx) * 4 + c] *= 1 + (gain - 1) * t }
    } }
    spots.append(["x": (Double(x) + 0.5) / Double(w), "y": (Double(y) + 0.5) / Double(h), "r": r / Double(max(w, h))])
}
var lines: [[[Double]]] = []
for k in 0..<3 {
    let x0 = Double(w) * (0.2 + 0.25 * Double(k)), y0 = Double(h) * 0.15
    let pts = (0...20).map { i -> [Double] in let t = Double(i) / 20; return [x0 + 30 * sin(t * 3), y0 + t * Double(h) * 0.25] }
    for i in 0..<(pts.count - 1) {
        let a = pts[i], b = pts[i + 1]
        for sIdx in 0...40 {
            let t = Double(sIdx) / 40, cx = a[0] + (b[0] - a[0]) * t, cy = a[1] + (b[1] - a[1]) * t
            for yy in Int(cy - 2)...Int(cy + 2) { for xx in Int(cx - 2)...Int(cx + 2) {
                guard xx >= 0, yy >= 0, xx < w, yy < h, hypot(Double(xx) + 0.5 - cx, Double(yy) + 0.5 - cy) <= 1.2 else { continue }
                for c in 0..<3 { px[(yy * w + xx) * 4 + c] = k == 1 ? px[(yy * w + xx) * 4 + c] * 2.5 : px[(yy * w + xx) * 4 + c] * 0.25 }
            } }
        }
    }
    lines.append(pts.map { [$0[0] / Double(w), $0[1] / Double(h)] })
}
// To 16-bit sRGB.
var out = [UInt16](repeating: 0, count: w * h * 4)
for i in 0..<(w * h) {
    for c in 0..<3 {
        let v = Double(min(max(px[i * 4 + c], 0), 1))
        let e = v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        out[i * 4 + c] = UInt16((e * 65535).rounded())
    }
    out[i * 4 + 3] = 65535
}
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let made = out.withUnsafeMutableBytes { raw -> CGImage? in
    CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w * 8, space: srgb,
              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)?.makeImage()
}
guard let made, let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, UTType.tiff.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(dest, made, nil)
guard CGImageDestinationFinalize(dest) else { exit(1) }
let json = try! JSONSerialization.data(withJSONObject: ["width": w, "height": h, "spots": spots, "lines": lines], options: [.prettyPrinted])
try! json.write(to: URL(fileURLWithPath: args[3]))
print("dusty: \(w) x \(h), \(spots.count) spots, \(lines.count) scratches")
