//  HalationComparison.swift — compare the same lamp with and without film back-reflection.
#if targetEnvironment(macCatalyst) && SPK_ENGINE
import SwiftUI

struct HalationComparisonButton: View {
    let frame: LibraryFrame
    let session: OpenFrameSession
    @Environment(AppServices.self) private var model
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label(L("Compare halation"), systemImage: "circle.dotted")
        }
        .accessibilityIdentifier("v5.develop.halation.compare")
        .padding(.horizontal, 16).padding(.vertical, 6)
        .sheet(isPresented: $presented) {
            HalationComparison(frame: frame, edit: session.edit, model: model)
        }
    }
}

private extension AppServices {
    func lampPreview(_ frame: LibraryFrame, edit: FrameEdit) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let job = RenderJob(frameID: UUID(), kind: .canvasDevelop, tier: .live, canvas: frame.canvas(edit),
                            layers: [.shoot], what: "halation preview", decodesOriginal: true,
                            original: darkroom.decodeSize(frame), opens: nil)
        guard darkroom.prepare(job, frame: frame, edit: edit, purpose: .halationProbe,
                               longEdge: frame.previewDevelopLongEdge(edit)) else { return nil }
        let id = scheduler.submit(job)
        defer { darkroom.forget(id) }
        let outcome = await withTaskCancellationHandler {
            await scheduler.outcome(of: id)
        } onCancel: {
            Task { @MainActor in self.scheduler.cancel(id) }
        }
        // Delivery can win the race with dismissal. Drain the card even if the view
        // has gone away: forget(_:) removes the request, not the delivered picture.
        let image = darkroom.takeAlone(id)
        guard case .finished = outcome, !Task.isCancelled else { return nil }
        return image
    }
}

private struct HalationComparison: View {
    let frame: LibraryFrame
    let edit: FrameEdit
    let model: AppServices
    @Environment(\.dismiss) private var dismiss
    @State private var pair: (off: CGImage, current: CGImage, strength: Double)?
    @State private var failed = false
    @State private var current = true
    @State private var point: CGPoint?
    @State private var radius = 6.0

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(L("Compare halation")).font(.headline)
                Spacer()
                Button(L("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(L("Develop preview · fixed grain seed · paper glare off")).font(.caption).foregroundStyle(.secondary)
            if let pair {
                Picker(L("Halation"), selection: $current) {
                    Text(L("Zero strength")).tag(false)
                    Text(L("Current strength") + String(format: " %.2f×", pair.strength)).tag(true)
                }.pickerStyle(.segmented)
                picture(current ? pair.current : pair.off)
                HStack {
                    Text(L("Core radius"))
                    Slider(value: $radius, in: 2...40, step: 1)
                    Text("\(Int(radius)) px").monospacedDigit()
                }
                readings(pair.off, pair.current).frame(minHeight: 104)
            } else if failed {
                Text(L("Preview unavailable")).frame(maxHeight: .infinity)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
        .padding(20).frame(minWidth: 460, idealWidth: 740, minHeight: 480, idealHeight: 680)
        .task {
            var look = edit
            // Paper glare draws fresh noise independently of the film grain seed.
            look.params.glareActive = false
            var zero = look
            zero.params.effects.halation = 0
            guard let a = await model.lampPreview(frame, edit: zero),
                  let b = await model.lampPreview(frame, edit: look),
                  a.width == b.width, a.height == b.height, a.colorSpace == b.colorSpace else {
                failed = true
                return
            }
            pair = (a, b, look.params.effects.halation)
        }
    }

    private func picture(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    let size = geo.size
                    if let point {
                        ForEach(1...3, id: \.self) { band in
                            let diameter = 2 * radius * CGFloat(band) * size.width / CGFloat(image.width)
                            Circle().stroke(.white, lineWidth: 1).shadow(color: .black, radius: 1)
                                .frame(width: diameter, height: diameter)
                                .position(x: point.x * size.width, y: point.y * size.height)
                        }
                    }
                    Color.clear.contentShape(Rectangle()).onTapGesture { location in
                        point = CGPoint(x: location.x / size.width, y: location.y / size.height)
                    }
                }
            }
            .clipped().frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func readings(_ off: CGImage, _ on: CGImage) -> some View {
        if let point {
            if let a = HalationRings.sample(off, at: point, radius: Int(radius)),
               let b = HalationRings.sample(on, at: point, radius: Int(radius)) {
                VStack(spacing: 4) {
                    Grid(horizontalSpacing: 12) {
                        GridRow {
                            Text("Y").hidden()
                            Text("Y₀ %")
                            Text("Y %")
                            Text(L("ΔY (pp)"))
                            Text("Δu′")
                            Text("Δv′")
                        }.foregroundStyle(.secondary)
                        row(L("Inner ring"), a.inner, b.inner)
                        row(L("Outer ring"), a.outer, b.outer)
                    }.monospacedDigit()
                    if a.clipped || b.clipped { Text(L("Core channel at preview limit")) }
                    // Check the zero-strength reference so a bright halo cannot flag itself.
                    if a.possibleNeighbour { Text(L("Possible nearby light")) }
                    if a.weakCore || b.weakCore { Text(L("Choose a brighter isolated core")) }
                }.font(.caption)
            } else {
                Text(L("Move inward or reduce the radius"))
            }
        } else {
            Text(L("Click an isolated light and fit the first circle to its core"))
        }
    }

    /// Do not imply a direction when a change rounds to zero at the displayed precision.
    private func signed(_ value: Double, digits: Int) -> String {
        let rounded = String(format: "%+.*f", digits, value)
        return Double(rounded) == 0 ? String(format: "%.*f", digits, 0.0) : rounded
    }

    private func row(_ name: String, _ a: HalationRings.Reading, _ b: HalationRings.Reading) -> some View {
        let delta = b.shift(from: a)
        return GridRow {
            Text(name)
            Text(String(format: "%.2f", 100 * a.y))
            Text(String(format: "%.2f", 100 * b.y))
            Text(signed(100 * (b.y - a.y), digits: 2))
            Text(delta.map { signed($0.x, digits: 4) } ?? "—")
            Text(delta.map { signed($0.y, digits: 4) } ?? "—")
        }
    }
}
#endif
