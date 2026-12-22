import SwiftUI

/// Read only the finished preview. This scope says nothing about RAW clipping.
struct WaveformPanel: View {
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model
    @State private var parade = false
    @State private var result: (Input, Plots)?
    @State private var failed = false
    @State private var holder = UUID().uuidString

    private struct Plots: Sendable {
        let luminance: CGImage
        let rgb: CGImage
    }

    private struct Input: Equatable, Sendable {
        let image: CGImage
        let transform: MaskMatrix

        static func == (a: Self, b: Self) -> Bool {
            a.image === b.image && a.transform == b.transform
        }

        func draw() -> Plots? {
            guard let waveform = SDRWaveform.measure(image, viewToImage: transform),
                  let y = waveform.raster(parade: false), let rgb = waveform.raster(parade: true) else { return nil }
            return Plots(luminance: y, rgb: rgb)
        }
    }

    private var input: Input? {
        // Observe both the base and the pass, including the transition to a neutral edit.
        let live = session.layer2.shown
        guard let frame = session.frame, let base = session.developed, let image = session.layer2.isActive ? live : session.developedCGImage else { return nil }
        let size = DevelopedFrameView.finishedSize(frame: frame, edit: session.edit, model: model, developed: base)
        let map = MaskFrame.view(finished: .identity, printCrop: session.edit.printCrop, finishedSize: size)
        return Input(image: image, transform: map)
    }

    var body: some View {
        let request = input
        let edge = session.developedCGImage.map { max($0.width, $0.height) }
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                VStack(alignment: .trailing, spacing: 0) {
                    Text("100")
                    Spacer()
                    Text("50")
                    Spacer()
                    Text("0")
                }
                .font(Theme.Font.ui(10)).monospacedDigit().foregroundStyle(Theme.secondaryText)
                GeometryReader { g in
                    ZStack {
                        grid(g.size)
                        if let (key, plots) = result, key == request {
                            Image(decorative: parade ? plots.rgb : plots.luminance, scale: 1)
                                .resizable().interpolation(.low)
                        } else if failed || request == nil {
                            Text(L("Waveform unavailable")).font(Theme.Font.ui(12)).foregroundStyle(Theme.secondaryText)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        if let x = session.waveformColumn {
                            ForEach(0..<(parade ? 3 : 1), id: \.self) { i in
                                Rectangle().fill(Theme.accent).frame(width: 1)
                                    .position(x: (CGFloat(i) + x) * g.size.width / (parade ? 3 : 1), y: g.size.height / 2)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let p) = phase { locate(p.x, width: g.size.width) }
                        else { session.waveformColumn = nil }
                    }
                    .gesture(DragGesture(minimumDistance: 0).onChanged { locate($0.location.x, width: g.size.width) }
                        .onEnded { _ in session.waveformColumn = nil })
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(parade ? L("RGB parade") : L("Luminance waveform"))
                    .accessibilityValue(request != nil && result?.0 == request ? "SDR" : "…")
                    .accessibilityIdentifier("waveform.plot")
                }
            }
            .frame(height: HistogramPanel.plot)
            HStack(spacing: 4) {
                Text(L("SDR · linear sRGB (%)")).foregroundStyle(Theme.secondaryText)
                Spacer(minLength: 2)
                mode("Y", rgb: false)
                mode("RGB", rgb: true)
            }
            .font(Theme.Font.ui(11, .medium))
            .frame(height: HistogramPanel.footer)
        }
        .task(id: request) {
            failed = false
            guard let request else { result = nil; return }
            let job = Task.detached(priority: .userInitiated) { request.draw() }
            let image = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            if !Task.isCancelled {
                failed = image == nil
                result = image.map { (request, $0) }
            }
        }
        .onAppear { session.layer2.display(holder, maxPixel: edge) }
        .onChange(of: edge) { _, value in session.layer2.display(holder, maxPixel: value) }
        .onDisappear {
            session.layer2.display(holder, maxPixel: nil)
            session.waveformColumn = nil
        }
    }

    private func mode(_ title: String, rgb: Bool) -> some View {
        Button {
            session.waveformColumn = nil
            parade = rgb
        } label: {
            Text(title).frame(width: 38, height: 19)
                .foregroundStyle(parade == rgb ? Theme.onSelection : Theme.secondaryText)
                .background(parade == rgb ? Theme.accent : Theme.card, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rgb ? L("RGB parade") : L("Luminance waveform"))
        .accessibilityAddTraits(parade == rgb ? .isSelected : [])
        .accessibilityIdentifier(rgb ? "waveform.rgb" : "waveform.y")
    }

    private func locate(_ x: CGFloat, width: CGFloat) {
        guard width > 0, (0...width).contains(x) else { session.waveformColumn = nil; return }
        let unit = x / width
        session.waveformColumn = parade && unit < 1 ? (unit * 3).truncatingRemainder(dividingBy: 1) : unit
    }

    private func grid(_ size: CGSize) -> some View {
        Path { path in
            for i in 0...4 {
                let y = size.height * CGFloat(i) / 4
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
            let divisions = parade ? 3 : 4
            for i in 1..<divisions {
                let x = size.width * CGFloat(i) / CGFloat(divisions)
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
        }
        .stroke(Theme.secondaryText.opacity(0.3), lineWidth: 0.75)
    }
}
