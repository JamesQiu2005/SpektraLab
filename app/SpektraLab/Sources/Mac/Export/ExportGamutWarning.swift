#if SPK_ENGINE
import SwiftUI

struct ExportGamutWarning: View {
    @Environment(AppServices.self) private var model
    @Environment(FrameCatalog.self) private var library
    let frame: LibraryFrame
    let target: CanvasGamut
    struct Area: Equatable {
        let key: Key
        let fraction: Double
    }
    struct AreaPreference: PreferenceKey {
        static var defaultValue: Area? { nil }
        static func reduce(value: inout Area?, nextValue: () -> Area?) {
            value = nextValue() ?? value
        }
    }
    struct Key: Equatable {
        let frame: LibraryFrame
        let target: CanvasGamut
    }
    private var key: Key { Key(frame: frame, target: target) }
    @State private var result: (Key, CGImage, Double)?
    @State private var unavailable: Key?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            if let result, result.0 == key {
                Image(decorative: result.1, scale: 1).resizable().interpolation(.none)
                    .preference(key: AreaPreference.self, value: Area(key: key, fraction: result.2))
            } else if unavailable == key {
                Text(L("Gamut warning unavailable")).padding(6).background(Theme.card, in: Capsule()).padding(8)
            } else {
                ProgressView().padding(8)
            }
        }
        .allowsHitTesting(false)
        .task(id: key) {
            let token = key
            result = nil
            unavailable = nil
            defer { if !Task.isCancelled && result == nil { unavailable = token } }
            guard let ask = gamutRequest(frame, model: model), let develop = frame.shownDevelop else { return }
            let crop = frame.edit.printCrop.onFinished(CGSize(width: develop.size.width, height: develop.size.height))
            let destination: OutputTransformer.Target
            switch target {
            case .displayP3: destination = .displayP3
            case .sRGB: destination = .sRGB
            case .adobeRGB: destination = .adobeRGB
            case .proPhoto: return
            }
            let edit = frame.edit.adjustments
            let layers = model.finishedLayers(frame)
            let adjusted = Layer2Local.acts(edit, layers)
            guard let device = model.darkroom.device,
                  let data = try? await model.darkroom.proofTransform(to: destination, from: adjusted ? .displayP3 : .proPhoto),
                  data.sourceCctfMode == (adjusted ? 0 : 1), data.matrix.count == 9, !Task.isCancelled else { return }
            let page = adjusted ? try? await model.darkroom.proofTransform(to: .displayP3, from: .proPhoto) : nil
            guard !adjusted || page != nil else { return }
            let m = data.matrix.map(Double.init)
            let id = frame.id
            let job = Task.detached(priority: .userInitiated) { () -> GamutWarningMap? in
                guard let grid = try? GamutSampleGrid.workingSamples(frameID: id, ask: ask, crop: crop) else { return nil }
                let a = SIMD3(m[0], m[3], m[6]), b = SIMD3(m[1], m[4], m[7]), c = SIMD3(m[2], m[5], m[8])
                let input: [SIMD4<Float>]
                if let page {
                    let w = grid.grid.sourceWidth
                    let pos = grid.grid.offsets.map { SIMD2(UInt32($0 % w), UInt32($0 / w)) }
                    let size = SIMD2(UInt32(w), UInt32(grid.grid.sourceHeight))
                    guard !Task.isCancelled,
                          let pixels = try? GamutEditedSamples.page(grid.values, positions: pos, size: size,
                                                                     device: device, transform: page, edit: edit,
                                                                     layers: layers, turns: grid.turns) else { return nil }
                    input = pixels
                } else { input = grid.values }
                func decode(_ x: Float) -> Double {
                    let v = Double(x)
                    if adjusted { return v <= 0.040449936 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
                    return v < 0.03125 ? v / 16 : pow(v, 1.8)
                }
                let linear = input.map { v -> SIMD4<Float> in
                    let rgb = a * decode(v.x) + b * decode(v.y) + c * decode(v.z)
                    return SIMD4(Float(rgb.x), Float(rgb.y), Float(rgb.z), 1)
                }
                return GamutWarningMap(width: grid.width, height: grid.height, linear: linear[...], white: a+b+c)
            }
            let map = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, let map, let image = map.hatching(),
                  let kept = library.frame(id) else { return }
            let current = MacShownFrame.of(kept, model: model, pending: true)
            guard current == token.frame, gamutRequest(current, model: model) == ask else { return }
            result = (token, image, map.fraction)
            #if DEBUG
            print("gamut-warning", destination.rawValue, map.count, map.flags.count, adjusted)
            #endif
        }
    }
}

@MainActor
private func gamutRequest(_ f: LibraryFrame, model: AppServices) -> FullRender.Ask? {
    guard case .developed = f.develop, !f.isPair, !f.isComposite, !f.edit.hdr,
          !f.edit.printCrop.hasPerspective,
          (!f.edit.adjustments.enabled || f.edit.layers?.active(.finished).isEmpty != false || model.finishedLayers(f) != nil) else { return nil }
    return FullRenderJobs.made(f, darkroom: model.darkroom)?.ask
}

struct ExportGamutButton: View {
    @Environment(AppServices.self) private var model
    let frame: LibraryFrame
    @Binding var showsGamut: Bool
    @Binding var showsDifference: Bool
    @State private var available: LibraryFrame?

    private func refresh() {
        if let ask = gamutRequest(frame, model: model),
           FullRender.Reader(ask.url, stamp: ask.stamp) != nil {
            available = frame
        } else {
            available = nil
            showsGamut = false
        }
    }

    var body: some View {
        let ready = available == frame
        let active = ready && showsGamut
        Button {
            showsDifference = false
            showsGamut.toggle()
        } label: {
            Image(systemName: "exclamationmark.triangle")
                .font(MacMetric.font(12, .semibold))
                .foregroundStyle(active ? Theme.onSelection : Theme.secondaryText)
                .frame(width: MacMetric.pt(30), height: MacMetric.pt(24))
                .background(active ? Theme.selection : Theme.card, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .opacity(ready ? 1 : 0.5)
        .help(ready ? L("Show out-of-gamut colours") : L("Gamut warning unavailable"))
        .accessibilityLabel(L("Show out-of-gamut colours"))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("mac.export.gamutWarning")
        .task(id: frame) { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .spkFullRenderEnded)) { note in
            if note.userInfo?["frame"] as? UUID == frame.id { refresh() }
        }
    }
}
#endif
