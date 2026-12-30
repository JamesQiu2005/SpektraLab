// Current-photo LUT auditions. The parent supplies the tile's dimensions,
// accessible name, selection and actions. This view owns no edit or history.
import SwiftUI

struct LUTThumbnail: View {
    let session: OpenFrameSession
    let asset: LUTAsset
    @State private var visible = false
    @State private var result: (key: LUTThumbnailKey, image: CGImage?)?

    var body: some View {
        let missing = !LUTLibrary.shared.present.contains(asset.id)
        let request = visible && !missing ? LUTThumbnailInput(session: session, asset: asset) : nil
        Color.primary.opacity(0.06)
            .overlay {
                if let result, result.key == request?.key, let image = result.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                        #if DEBUG
                        .onAppear { LUTThumbnailRenderer.shared.counters.displayed += 1 }
                        #endif
                } else {
                    let failed = missing || (result != nil && result?.key == request?.key)
                    Image(systemName: failed ? "exclamationmark.triangle" : "photo")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            // Lazy containers can prepare a row before it is on screen.
            // Only intersecting cells can enqueue table reads.
            .onGeometryChange(for: Bool.self) { proxy in
                guard proxy.size.width > 0, proxy.size.height > 0 else { return false }
                guard let viewport = proxy.bounds(of: .scrollView) else { return true }
                return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
            } action: { visible = $0 }
            .task(id: request?.key, priority: .utility) {
                result = nil
                guard let request else { return }
                // A fast scroll or a held slider should not read the tables
                // for every transient row or intermediate intensity.
                do { try await Task.sleep(for: .milliseconds(85)) } catch { return }
                guard !Task.isCancelled else { return }
                #if DEBUG
                LUTThumbnailRenderer.shared.counters.requested += 1
                #endif
                let image = await LUTThumbnailRenderer.shared.image(request)
                guard !Task.isCancelled, visible, request.key.change == session.layer2.thumbnailChange else { return }
                #if DEBUG
                if image == nil { LUTThumbnailRenderer.shared.counters.failed += 1 }
                #endif
                result = (request.key, image)
            }
            .onDisappear { result = nil }
    }
}

struct LUTThumbnailInput: Sendable {
    let key: LUTThumbnailKey
    let picture: PictureRef
    let adjustments: Adjustments
    let layers: FinishedLayers?
    let marks: WatermarkComposite.Marks?

    @MainActor init?(session: OpenFrameSession, asset: LUTAsset) {
        let live = session.layer2
        // Never use Layer2Live.shown, a Library tile or an export proxy:
        // all can already contain the selected table. Use the exact input
        // the live layer reads, including a kept develop when available.
        guard let picture = live.picture, !session.isCatchingUp else { return nil }
        let input = session.shownAdjustments
        let crop: Geometry = session.frame?.isPair == true ? .default : session.edit.printCrop
        key = LUTThumbnailKey(frame: session.frameID, revision: live.thumbnailSession,
                              change: live.thumbnailChange, asset: asset, input: input,
                              hdr: session.edit.holdsLUTForHDR, crop: crop)
        self.picture = picture
        adjustments = key.candidate(input)
        layers = input.enabled ? live.layers : nil
        marks = live.marks?.marks
    }
}

/// One small ungraded source shared by all visible tiles. All mutable state
/// below is confined to the thumbnail queue. No changes to the page, export
/// service, or their caches of recently selected GPU tables.
final class LUTThumbnailRenderer: @unchecked Sendable {
    static let shared = LUTThumbnailRenderer()
    static let edge = 176
    #if DEBUG
    @MainActor fileprivate(set) var counters = (requested: 0, displayed: 0, failed: 0)
    #endif
    private let queue = LUTThumbnailQueue<CGImage>()
    private let tables = LUTTableCache()
    private var source: (session: UUID, picture: PictureRef, pixels: Layer2Source)?
    private var observers: [NSObjectProtocol] = []

    private init() {
        for name in [UIApplication.didReceiveMemoryWarningNotification, .spkReclaim, .spkMemoryWarning] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.clear()
            })
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func clear() {
        queue.clear { [weak self] in
            self?.source = nil
            self?.tables.drop()
        }
    }

    func image(_ input: LUTThumbnailInput) async -> CGImage? {
        guard LUTRegistry.shared.entry(input.key.id)?.encoding == input.key.encoding else { return nil }
        return await queue.read(input.key) { [self] ticket in
            let key = input.key
            guard let renderer = Layer2Renderer.shared, !ticket.cancelled,
                  LUTRegistry.shared.entry(key.id)?.encoding == key.encoding else { return nil }
            if source?.session != key.revision || source?.picture != input.picture {
                source = nil
                guard let image = Layer2Work.image(of: input.picture, maxPixel: Self.edge),
                      !ticket.cancelled, let made = try? renderer.source(image, maxPixel: Self.edge) else { return nil }
                source = (key.revision, input.picture, made)
            }
            // A failed table resolution must not silently show the ungraded
            // photo. Keep at most this candidate's upload for this single pass.
            defer { tables.drop() }
            guard let pixels = source?.pixels, !ticket.cancelled,
                  let pass = Layer2LUTPass.resolve(input.adjustments, device: renderer.device, cache: tables),
                  !ticket.cancelled, LUTRegistry.shared.entry(key.id)?.encoding == key.encoding else { return nil }
            do {
                let local = try Layer2Work.local(input.layers, input.adjustments, renderer)
                guard !ticket.cancelled else { return nil }
                let (image, _) = try renderer.image(pixels, input.adjustments, local: local, candidate: pass)
                guard !ticket.cancelled else { return nil }
                let crop = key.crop.onFinished(CGSize(width: image.width, height: image.height))
                let result = try WatermarkComposite.finished(image, crop: crop, marks: input.marks)
                // A plain crop can keep its parent's full allocation alive.
                return (result, max(pixels.bytes, result.bytesPerRow * result.height))
            } catch { return nil }
        }
    }
}
