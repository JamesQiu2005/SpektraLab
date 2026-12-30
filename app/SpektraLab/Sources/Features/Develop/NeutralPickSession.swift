//  NeutralPickSession.swift — the page's side of the neutral-grey eyedroppers (`NeutralPick`): which one is
//  out, whether this frame can take it, and the click on the canvas turned into a white balance.
//
//  The canvas hands over the click as a point of the picture it shows (normalised, top-left): the develop
//  through Edit's crop of the finished picture. That is taken back through that crop to the develop
//  (`Geometry.sourcePoint(forOutput:)`) — where the print's eyedropper reads its colour — and on through the
//  photo's own cut, its straighten, turns and perspective, to the original (`Geometry.originalPoint`), where
//  the decode's eyedropper does.

import ImageIO
import SwiftUI

extension OpenFrameSession {
    /// Why this frame's `target` eyedropper cannot be used, or nil when it can.
    func neutralPickRefusal(_ target: NeutralPick.Target) -> String? {
        guard let frame else { return L("This picture cannot be opened") }
        if frame.isPair { return L("Not on a half-frame pair") }
        switch target {
        case .print:
            return nil
        case .decode:
            if !frame.isRAW { return L("RAW files only") }
            // The develop is then the film's whole canvas, its border and holes round the picture: a point on it
            // is no point of the original.
            if edit.filmEdge.effective { return L("Not with a film edge on") }
            if frame.developSource.map({ FileManager.default.fileExists(atPath: $0.path) }) != true { return L("Original missing") }
            return nil
        }
    }

    /// The eyedropper's button: out, or put away when it is out already.
    func toggleNeutralPick(_ target: NeutralPick.Target) {
        colourSampler.dismiss()
        neutralNote = nil
        neutralPick = neutralPick == target ? nil : target
    }

    /// A click on the canvas while an eyedropper is out, `n` in the picture shown (normalised, top-left).
    func pickNeutral(at n: CGPoint) {
        guard let target = neutralPick, let frame else { return }
        neutralPick = nil
        guard (0...1).contains(n.x), (0...1).contains(n.y) else { neutralNote = L("Click on the picture"); return }
        guard let image = developedCGImage ?? Self.keptDevelop(frame) else { neutralNote = L("The picture is still developing"); return }
        let size = CGSize(width: image.width, height: image.height)
        // Through Edit's crop of the finished picture, to the develop.
        let onDevelop = edit.printCrop.isIdentity ? n : edit.printCrop.sourcePoint(forOutput: n, imageSize: size)
        switch target {
        case .print:
            guard let c = NeutralPick.inspect(image, at: onDevelop)?.mean,
                  let balance = NeutralPick.printBalance(r: c.x, g: c.y, b: c.z) else {
                neutralNote = L("Too dark to have a colour: choose a lighter grey")
                return
            }
            beganEdit()
            changeEdit { a in
                a[.temperature] = balance.temperature.rounded()
                a[.tint] = balance.tint.rounded()
            }
            endedEdit()
            neutralNote = balance.clamped ? L("As near grey as Temperature and Tint reach")
                : L("Temperature \(Fmt.signed(balance.temperature.rounded(), decimals: 0)), Tint \(Fmt.signed(balance.tint.rounded(), decimals: 0))")
        case .decode:
            guard let url = frame.developSource else { return }
            let original = CGSize(width: frame.originalSize.width, height: frame.originalSize.height)
            let point = edit.geometry.originalPoint(forOutput: onDevelop, imageSize: original)
            let settings = edit.decode, start = (edit.decode.temperature, edit.decode.tint)
            neutralNote = L("Measuring the grey…")
            Task { [weak self] in
                let found = await Task.detached(priority: .userInitiated) {
                    NeutralPick.decodeBalance(url: url, settings: settings, at: point, start: start)
                }.value
                guard let self else { return }
                guard let found else { self.neutralNote = L("Too dark to have a colour: choose a lighter grey"); return }
                #if DEBUG
                NSLog("[neutral] decode at (%.4f, %.4f): %.0f K, tint %.1f, residual %.4f after %d steps",
                      point.x, point.y, found.temperature, found.tint, found.residual, found.steps)
                #endif
                self.change { e in
                    e.decode.setCustom(temperature: found.temperature.rounded(), tint: found.tint.rounded())
                }
                self.neutralNote = found.residual < 0.02
                    ? L("White balance \(Int(found.temperature.rounded())) K, tint \(Fmt.signed(found.tint.rounded(), decimals: 0))")
                    : L("As near grey as the white balance reaches")
            }
        }
    }

    /// The frame's kept develop, read from its file: the picture the canvas shows before the page's own lands.
    fileprivate static func keptDevelop(_ frame: LibraryFrame) -> CGImage? {
        guard let url = frame.shownDevelop?.picture.fileURL ?? frame.picture.fileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

/// The eyedropper's button, at a white balance's ↺: out (lit) or put away, and greyed where this frame cannot take it.
struct NeutralPickButton: View {
    let session: OpenFrameSession
    let target: NeutralPick.Target
    var diameter: CGFloat = 28

    var body: some View {
        let refusal = session.neutralPickRefusal(target)
        let out = session.neutralPick == target
        Button { session.toggleNeutralPick(target) } label: {
            Image(systemName: "eyedropper")
                .font(.system(size: diameter * 0.5, weight: .medium))
                .foregroundStyle(out ? Theme.onSelection : Theme.text)
                .frame(width: diameter, height: diameter)
                .background(out ? Theme.selection : Theme.card, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressStyle())
        .disabled(refusal != nil)
        .opacity(refusal == nil ? 1 : Theme.disabledOpacity)
        .help(refusal ?? L("Click a neutral grey in the picture"))
        .accessibilityLabel(L("Neutral grey"))
        .accessibilityHint(refusal ?? L("Click a neutral grey in the picture"))
        .accessibilityAddTraits(out ? .isSelected : [])
        .accessibilityIdentifier("neutral.\(target.rawValue)")
    }
}

/// Keep pointer motion local. Only the tap may change an edit.
struct NeutralPickCanvas: View {
    let session: OpenFrameSession
    let shown: CGRect
    @State private var pointer: CGPoint?
    @State private var kept: CGImage?
    @State private var triedKept = false

    private func normalised(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - shown.minX) / shown.width, y: (point.y - shown.minY) / shown.height)
    }

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { tap in
                guard shown.width > 1, shown.height > 1 else { return }
                session.pickNeutral(at: normalised(tap.location))
            })
            .onContinuousHover { phase in
                if case .active(let p) = phase, shown.contains(p) {
                    MacCursor.eyedropper()
                    if session.neutralPick == .print {
                        pointer = p
                        if session.developedCGImage == nil, !triedKept, let frame = session.frame {
                            triedKept = true
                            kept = OpenFrameSession.keptDevelop(frame)
                        }
                    }
                } else {
                    pointer = nil
                    MacCursor.arrow()
                }
            }
            .onDisappear { pointer = nil; kept = nil; triedKept = false; MacCursor.arrow() }
            .onChange(of: session.developed?.picture) { _, _ in pointer = nil; kept = nil; triedKept = false }
            .onChange(of: session.neutralPick) { _, _ in pointer = nil; kept = nil; triedKept = false }
            .accessibilityIdentifier("neutral.canvas")
            #if DEBUG
            .onChange(of: shown, initial: true) { _, rect in
                if MacEditRefreshCheck.sampleSurface?.first == session.frameID, rect.width > 1, rect.height > 1 {
                    pointer = CGPoint(x: rect.midX, y: rect.midY)
                }
            }
            #endif
            .overlay {
                if session.neutralPick == .print, let pointer, shown.contains(pointer),
                   shown.width > 1, shown.height > 1, let image = session.developedCGImage ?? kept {
                    preview(image, at: pointer).allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder private func preview(_ image: CGImage, at point: CGPoint) -> some View {
        let size = CGSize(width: image.width, height: image.height)
        let crop = session.edit.printCrop
        let n = normalised(point)
        let source = crop.isIdentity ? n : crop.sourcePoint(forOutput: n, imageSize: size)
        if let patch = NeutralPick.inspect(image, at: source) {
            let r = patch.bounds
            let box = Path { path in
                for corner in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                               CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)] {
                    let p = CGPoint(x: corner.x / size.width, y: corner.y / size.height)
                    let q = crop.isIdentity ? p : crop.outputPoint(forSource: p, imageSize: size)
                    let screen = CGPoint(x: shown.minX + q.x * shown.width, y: shown.minY + q.y * shown.height)
                    if path.isEmpty { path.move(to: screen) } else { path.addLine(to: screen) }
                }
                path.closeSubpath()
            }
            GeometryReader { proxy in
                box.stroke(.black.opacity(0.8), lineWidth: 3)
                box.stroke(.white, lineWidth: 1)
                readout(patch)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: point.x < proxy.size.width / 2 ? .topTrailing : .topLeading)
            }
            .clipped()
        }
    }

    private func readout(_ patch: NeutralPick.Patch) -> some View {
        let e = patch.endpoints
        let limits = e != .zero
        let scale = 100 / Double(patch.count)
        let rgb = String(format: "R %.0f%%   G %.0f%%   B %.0f%%", Double(e.x) * scale, Double(e.y) * scale, Double(e.z) * scale)
        let spread = patch.spread.map { String(format: "%.1f%%", 100 * $0) } ?? "—"
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Image(systemName: "viewfinder")
                Text(verbatim: "\(Int(patch.bounds.width)) × \(Int(patch.bounds.height)) px")
                Spacer()
                Text(L("Colour spread"))
                Text(verbatim: spread)
            }
            HStack {
                Text(L("Channel limits"))
                Spacer()
                Text(verbatim: rgb)
            }
            Divider().overlay(.white.opacity(0.25))
            if limits { Label(L("Check for glare or deep shadows"), systemImage: "exclamationmark.triangle") }
            if patch.varied { Label(L("Check for a colour edge"), systemImage: "exclamationmark.triangle") }
            if !limits && !patch.varied { Text(L("Even colour can still have a tint")) }
        }
        .font(Theme.Font.ui(12, .medium)).monospacedDigit()
        .foregroundStyle(Color.white)
        .frame(maxWidth: 246)
        .padding(10)
        .background(.black.opacity(0.83), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("neutral.sample")
        #if DEBUG
        .onAppear { MacEditRefreshCheck.sampleSurface?.quality = patch }
        .onDisappear { MacEditRefreshCheck.sampleSurface?.quality = nil }
        #endif
    }
}
