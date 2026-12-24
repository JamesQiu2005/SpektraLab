// canvas_record.swift -- the app's window at the display's rate, from outside it (ScreenCaptureKit), while
// `--canvas-motion-check --canvas-motion-only record` runs (tools/canvas_motion_check.sh --record).
//
//   canvas_record PID OUT      OUT/canvas.txt: the canvas in the window (fractions x y w h), written by the app
//
// Each new frame of the canvas's middle is read for where the picture's black square is and where the overlay on it is
// (the accent's or the overlay's red pixels, Compare's white line): OUT/frames.csv, one line a frame, on the host's clock
// (CACurrentMediaTime). Every third frame is kept as OUT/frames/<n>.png. Stops when OUT/recorded is written.
import AppKit
import CoreMedia
import ScreenCaptureKit

struct Box {
    var n = 0, sx = 0.0, sy = 0.0, x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
    mutating func add(_ x: Int, _ y: Int) { n += 1; sx += Double(x) + 0.5; sy += Double(y) + 0.5; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
    var words: String { n == 0 ? "0,,,,,," : String(format: "%d,%.2f,%.2f,%d,%d,%d,%d", n, sx / Double(n), sy / Double(n), x0, x1, y0, y1) }
}

final class Output: NSObject, SCStreamOutput {
    let out: URL
    var lines = ["t,black_n,black_x,black_y,black_x0,black_x1,black_y0,black_y1,accent_n,accent_x,accent_y,accent_x0,accent_x1,accent_y0,accent_y1,red_n,red_x,red_y,red_x0,red_x1,red_y0,red_y1,white_n,white_x,white_y,white_x0,white_x1,white_y0,white_y1,line_x,line_n"]
    var count = 0
    let save = DispatchQueue(label: "save", qos: .utility)
    init(_ out: URL) { self.out = out }
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        CVPixelBufferLockBaseAddress(px, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(px, .readOnly) }
        let w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px), row = CVPixelBufferGetBytesPerRow(px)
        let p = CVPixelBufferGetBaseAddress(px)!.assumingMemoryBound(to: UInt8.self)
        var black = Box(), accent = Box(), red = Box(), white = Box()
        // The picture first (its flat grey), so the page's dark ground round it is never taken for the square.
        var grey = Box()
        for y in stride(from: 0, to: h, by: 4) {
            let r0 = p + y * row
            for x in stride(from: 0, to: w, by: 4) {
                let b = Int(r0[4 * x]), g = Int(r0[4 * x + 1]), r = Int(r0[4 * x + 2])
                if g > 70 && g < 215 && abs(r - g) < 25 && abs(b - g) < 25 { grey.add(x, y) }
            }
        }
        let gx = (grey.x0 == Int.max ? 0 : grey.x0 + 4)...max(grey.x0 == Int.max ? 0 : grey.x0 + 4, grey.x1 - 4)
        let gy = (grey.y0 == Int.max ? 0 : grey.y0 + 4)...max(grey.y0 == Int.max ? 0 : grey.y0 + 4, grey.y1 - 4)
        var columns = [Int](repeating: 0, count: w)
        for y in 0..<h {
            let r0 = p + y * row
            for x in 0..<w {
                let b = Int(r0[4 * x]), g = Int(r0[4 * x + 1]), r = Int(r0[4 * x + 2])
                if r < 45 && g < 45 && b < 45 { if gx.contains(x), gy.contains(y) { black.add(x, y) } }
                else if r > 235 && g > 235 && b > 235 { white.add(x, y); columns[x] += 1 }
                else if r > 190 && g > 130 && g < 195 && b < 130 && r - b > 85 { accent.add(x, y) }
                else if r - g > 45 && r - b > 45 { red.add(x, y) }
            }
        }
        lines.append(String(format: "%.6f,", t) + [black, accent, red, white].map(\.words).joined(separator: ",") + ",\(columns.indices.max { columns[$0] < columns[$1] } ?? 0),\(columns.max() ?? 0)")
        if count % 3 == 0 {
            let ci = CIImage(cvPixelBuffer: px)
            if let cg = CIContext().createCGImage(ci, from: ci.extent) {
                let url = out.appendingPathComponent(String(format: "frames/%05d.png", count))
                save.async { if let d = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) { try? d.write(to: url) } }
            }
        }
        count += 1
    }
}

@main struct Main {
    static func main() async throws {
        _ = await MainActor.run { NSApplication.shared }        // the window server's side, before any capture
        let a = CommandLine.arguments
        let pid = pid_t(a[1])!, out = URL(fileURLWithPath: a[2])
        guard CGPreflightScreenCaptureAccess() else { print("canvas_record: UNREACHED no Screen Recording permission for this terminal"); exit(3) }
        try? FileManager.default.createDirectory(at: out.appendingPathComponent("frames"), withIntermediateDirectories: true)
        let place = out.appendingPathComponent("canvas.txt")
        while !FileManager.default.fileExists(atPath: place.path) {
            if kill(pid, 0) != 0 { print("canvas_record: the app went"); exit(2) }
            try await Task.sleep(for: .milliseconds(200))
        }
        let f = try String(contentsOf: place, encoding: .utf8).split(separator: " ").map { Double($0)! }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let win = content.windows.filter({ $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 400 && $0.frame.height > 300 }).max(by: { $0.frame.width < $1.frame.width }) else {
            print("canvas_record: no window of \(pid)"); exit(2)
        }
        let W = win.frame.width, H = win.frame.height
        let mid = CGPoint(x: (f[0] + f[2] / 2) * W, y: (f[1] + f[3] / 2) * H)
        let half = CGSize(width: min(f[2] * W * 0.42, 340), height: min(f[3] * H * 0.36, 240))
        let config = SCStreamConfiguration()
        let filter = SCContentFilter(desktopIndependentWindow: win)
        let k = CGFloat(filter.pointPixelScale)
        config.sourceRect = CGRect(x: mid.x - half.width, y: mid.y - half.height, width: 2 * half.width, height: 2 * half.height)
        config.width = Int(2 * half.width * k); config.height = Int(2 * half.height * k)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 8
        config.showsCursor = false
        let output = Output(out)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames", qos: .userInteractive))
        try await stream.startCapture()
        try "".write(to: out.appendingPathComponent("recording"), atomically: true, encoding: .utf8)
        while !FileManager.default.fileExists(atPath: out.appendingPathComponent("recorded").path), kill(pid, 0) == 0 {
            try await Task.sleep(for: .milliseconds(200))
        }
        try? await stream.stopCapture()
        output.save.sync {}
        try output.lines.joined(separator: "\n").write(to: out.appendingPathComponent("frames.csv"), atomically: true, encoding: .utf8)
        print("canvas_record: \(output.count) frames of \(config.width) x \(config.height), \(k) px a point")
    }
}
