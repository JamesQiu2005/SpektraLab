import SwiftUI

extension OpenFrameSession {
    var sampleImage: CGImage? {
        guard !edit.hdr, !isCatchingUp, !controlHeld, toolPreview.active == nil, !watermarkOverlayLive,
              let picture = developed?.picture, picture == layer2.picture, frame?.isComposite == false else { return nil }
        if layer2.isActive {
            guard let image = layer2.finishedImage, let base = developedCGImage,
                  image.width == base.width, image.height == base.height else { return nil }
            return image
        }
        return developedCGImage
    }
}

struct ColourSamplerPanel: View {
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model

    @State private var holder = UUID().uuidString

    var body: some View {
        // Hold the full SDR preview while metering. A fit-sized pass changes
        // the photo area covered by 25 pixels as the canvas zooms or crops.
        let edge = session.developedCGImage.map { max($0.width, $0.height) }
        let sampler = session.colourSampler
        let image = session.sampleImage
        let finished = session.frame.flatMap { model.finishedToSource($0, edit: session.edit) }
        let view = session.frame.flatMap { frame in
            let size = DevelopedFrameView.finishedSize(frame: frame, edit: session.edit, model: model, developed: session.developed)
            return finished.map { MaskFrame.view(finished: $0, printCrop: session.edit.printCrop, finishedSize: size) }
        }
        let readings: [ColourSample?] = sampler.pins.map { pin in
            guard let image, let finished, let view, let pin, pin.location(in: view) != nil else { return nil }
            return pin.read(image, finishedToSource: finished)
        }
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { i in
                row(i, sampler.pins[i], readings[i])
                    .frame(height: HistogramPanel.plot / 3)
            }
            HStack {
                Text(image == nil ? L("Sample unavailable") : sampler.placing != nil ? L("Click the picture to place a sample") :
                    ("5×5 · " + (readings.compactMap { $0?.profile }.first ?? "RGB") + " · Lab D50"))
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 3)
                Button {
                    for i in readings.indices {
                        if let read = readings[i] { session.colourSampler.pins[i]?.reference = read }
                    }
                } label: { Text(L("Set reference")) }
                .buttonStyle(.plain).foregroundStyle(Theme.accent)
                .disabled(!readings.contains { $0 != nil })
                .accessibilityIdentifier("sampler.reference")
            }
            .font(Theme.Font.ui(12)).foregroundStyle(Theme.secondaryText)
            .frame(height: HistogramPanel.footer)
        }
        #if DEBUG
        .onChange(of: readings, initial: true) { _, values in
            MacEditRefreshCheck.sampleSurface?.panel = session.frameID
            MacEditRefreshCheck.sampleSurface?.readings = values
        }
        .onDisappear {
            if MacEditRefreshCheck.sampleSurface?.panel == session.frameID {
                MacEditRefreshCheck.sampleSurface?.panel = nil
            }
        }
        #endif
        .onAppear { session.layer2.display(holder, maxPixel: edge) }
        .onChange(of: edge) { _, next in session.layer2.display(holder, maxPixel: next) }
        .onDisappear { session.layer2.display(holder, maxPixel: nil) }
    }

    private func row(_ i: Int, _ pin: ColourPin?, _ read: ColourSample?) -> some View {
        let armed = session.colourSampler.placing == i
        return HStack(spacing: 5) {
            Button {
                MaskTools.shared.putDown()
                session.neutralPick = nil
                session.neutralNote = nil
                session.colourSampler.placing = armed ? nil : i
            } label: {
                HStack(spacing: 6) {
                    Text("\(i + 1)").frame(width: 21, height: 21)
                        .foregroundStyle(armed ? Theme.onSelection : Theme.text)
                        .background(armed ? Theme.accent : Theme.card, in: Circle())
                    if let read, let pin {
                        let rgb = read.rgb * 255
                        Text(String(format: "RGB %.0f %.0f %.0f", rgb.x, rgb.y, rgb.z))
                        Text(String(format: "Lab %.1f %.1f %.1f", read.lab.x, read.lab.y, read.lab.z))
                        Spacer(minLength: 0)
                        Text(String(format: "ΔE %.1f", read.deltaE76(from: pin.reference)))
                            .foregroundStyle(Theme.accent)
                    } else {
                        Text(pin == nil ? L("Place sample") : L("Sample unavailable"))
                            .foregroundStyle(Theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                }
                .lineLimit(1).minimumScaleFactor(0.75).contentShape(Rectangle())
            }
            .disabled(session.sampleImage == nil)
            .accessibilityIdentifier("sampler.point.\(i + 1)")
            if pin != nil {
                Button {
                    session.colourSampler.pins[i] = nil
                    if armed { session.colourSampler.placing = nil }
                } label: { Image(systemName: "xmark").frame(width: 22, height: 24) }
                .accessibilityLabel(L("Remove sample"))
                .accessibilityIdentifier("sampler.remove.\(i + 1)")
            }
        }
        .buttonStyle(.plain).font(Theme.Font.ui(12)).monospacedDigit().foregroundStyle(Theme.text)
    }
}

struct ColourPinOverlay: View {
    let session: OpenFrameSession
    let shown: CGRect
    let viewToSource: MaskMatrix
    let finishedToSource: MaskMatrix

    var body: some View {
        ZStack {
            if session.colourSampler.placing != nil {
                Color.clear.contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        guard shown.width > 1, shown.height > 1, let image = session.sampleImage else { return }
                        session.colourSampler.place(tap.location, shown: shown, view: viewToSource,
                                                    finished: finishedToSource, image: image, frameID: session.frameID)
                    })
                    .accessibilityIdentifier("sampler.canvas")
            }
            ForEach(0..<3, id: \.self) { i in
                if let p = session.colourSampler.pins[i]?.location(in: viewToSource) {
                    Circle().stroke(.white, lineWidth: 1.5).frame(width: 12, height: 12)
                        .shadow(color: .black, radius: 1)
                        .overlay {
                            Text("\(i + 1)").font(Theme.Font.ui(12, .semibold))
                                .foregroundStyle(.white).frame(width: 18, height: 18)
                                .background(.black.opacity(0.8), in: Circle()).offset(x: 11, y: -11)
                        }
                        .position(x: shown.minX + p.x * shown.width, y: shown.minY + p.y * shown.height)
                        .allowsHitTesting(false)
                        #if DEBUG
                        .onAppear { MacEditRefreshCheck.sampleSurface?.markers.insert(i) }
                        .onDisappear { MacEditRefreshCheck.sampleSurface?.markers.remove(i) }
                        #endif
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        #if DEBUG
        .onChange(of: shown, initial: true) { _, rect in
            if rect.width > 1, rect.height > 1, MacEditRefreshCheck.sampleSurface?.first == session.frameID {
                MacEditRefreshCheck.sampleSurface?.placement = (rect, viewToSource, finishedToSource)
            }
        }
        #endif
    }
}
