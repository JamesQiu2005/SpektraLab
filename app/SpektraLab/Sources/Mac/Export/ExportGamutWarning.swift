#if SPK_ENGINE
import SwiftUI

/// Only the File viewer supplies a target. A cold library can still show *preview* samples
/// for narrower spaces. Never label them as samples of the ProPhoto render on disk.
struct ExportGamutWarning: View {
    @Environment(AppServices.self) private var model
    @Environment(FrameCatalog.self) private var library
    let frame: LibraryFrame
    let target: CanvasGamut
    let live: Layer2Live?

    struct Area: Equatable {
        let frameID: UUID
        let target: CanvasGamut
        let fraction: Double
        let preview: Bool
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
        let edited: PictureRef?
        let revision: Int
    }
    private var key: Key {
        Key(frame: frame, target: target, edited: Layer2Copies.shared.currentPicture(frame), revision: revision)
    }

    @State private var revision = 0
    @State private var result: (Key, CGImage, Area)?
    @State private var unavailable: Key?

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.clear
            if let result, result.0 == key {
                Image(decorative: result.1, scale: 1).resizable().interpolation(.none)
                    .preference(key: AreaPreference.self, value: result.2)
            } else if unavailable == key {
                Text(L("Gamut warning unavailable"))
                    .font(MacMetric.font(12, .medium)).foregroundStyle(Theme.text)
                    .padding(6).background(Theme.sheet, in: RoundedRectangle(cornerRadius: 6)).padding(8)
            } else {
                ProgressView().padding(8)
            }
        }
        .allowsHitTesting(false)
        .onReceive(NotificationCenter.default.publisher(for: .spkFullRenderEnded)) { note in
            if note.userInfo?["frame"] as? UUID == frame.id, note.userInfo?["made"] as? Bool == true { revision += 1 }
        }
        .task(id: key) { await measure(key) }
    }

    private func measure(_ token: Key) async {
        result = nil
        unavailable = nil
        defer { if !Task.isCancelled && result == nil { unavailable = token } }
        guard frame.develop == .developed, !frame.isComposite, !frame.filmedEdit.holdsLUTForHDR,
              let develop = frame.shownDevelop, !frame.edit.printCrop.hasPerspective else { return }
        let crop = frame.edit.printCrop.onFinished(CGSize(width: develop.size.width, height: develop.size.height))
        let destination: OutputTransformer.Target
        switch target {
        case .displayP3: destination = .displayP3
        case .sRGB: destination = .sRGB
        case .adobeRGB: destination = .adobeRGB
        case .proPhoto: return
        }
        let edit = frame.edit.drawnAdjustments
        let layers = model.finishedLayers(frame)
        let id = frame.id
        let ask = FullRenderJobs.made(frame, darkroom: model.darkroom)?.ask
        let cached = ask.flatMap { FullRender.Reader($0.url, stamp: $0.stamp) } != nil
        let requiresMasks = edit.enabled && frame.edit.layers?.active(.finished).isEmpty == false
        let preview = !cached || (requiresMasks && layers == nil)
        let source = preview ? await MacPrinterProof.preview(frame, live: live) : nil
        guard !preview || (source != nil && target.proofs), !Task.isCancelled else { return }
        let adjusted = Layer2Local.acts(edit, layers)
        let p3 = adjusted || preview
        guard let device = model.darkroom.device,
              let data = try? await model.darkroom.proofTransform(to: destination, from: p3 ? .displayP3 : .proPhoto),
              data.sourceCctfMode == (p3 ? 0 : 1), data.matrix.count == 9, !Task.isCancelled else { return }
        let page = adjusted && !preview ? try? await model.darkroom.proofTransform(to: .displayP3, from: .proPhoto) : nil
        guard !adjusted || preview || page != nil else { return }
        let job = Task.detached(priority: .userInitiated) { () -> (CGImage, Double)? in
            let input: [SIMD4<Float>]
            let width: Int, height: Int
            if let source {
                guard let grid = GamutSampleGrid.preview(source, crop: crop) else { return nil }
                (width, height, input) = grid
            } else {
                guard let ask, let grid = try? GamutSampleGrid.workingSamples(frameID: id, ask: ask, crop: crop) else { return nil }
                width = grid.width
                height = grid.height
                if let page {
                    let w = grid.grid.sourceWidth
                    let pos = grid.grid.offsets.map { SIMD2(UInt32($0 % w), UInt32($0 / w)) }
                    let size = SIMD2(UInt32(w), UInt32(grid.grid.sourceHeight))
                    guard !Task.isCancelled, let pixels = try? GamutEditedSamples.page(
                        grid.values, positions: pos, size: size, device: device, transform: page,
                        edit: edit, layers: layers, turns: grid.turns) else { return nil }
                    input = pixels
                } else { input = grid.values }
            }
            guard !Task.isCancelled, let map = GamutWarningMap(width: width, height: height, pixels: input,
                                                             matrix: data.matrix, displayP3: p3),
                  let image = map.hatching() else { return nil }
            return (image, map.fraction)
        }
        let made = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, let made, token == key,
              let kept = library.frame(id), MacShownFrame.of(kept, model: model, pending: true) == frame else { return }
        result = (token, made.0, Area(frameID: id, target: target, fraction: made.1, preview: preview))
    }
}
#endif
