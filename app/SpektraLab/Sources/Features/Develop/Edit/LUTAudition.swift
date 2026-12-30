// A hover belongs to the edit inspector and the canvas on that same page.
// No candidate is handed to OpenFrameSession.change, moving, Layer2Live.show,
// CanvasPictures, the photo's histogram, the reference view, or an export.
import SwiftUI
import UIKit

extension View {
    func lutAudition(session: OpenFrameSession, asset: LUTAsset) -> some View {
        modifier(LUTAuditionTile(session: session, asset: asset))
    }

    func lutAuditionScope(session: OpenFrameSession, active: Bool) -> some View {
        modifier(LUTAuditionScope(session: session, active: active))
    }
}

extension OpenFrameSession {
    func cancelLUTAudition() { lutAudition.interrupt() }
    var auditionedLUTID: String? { lutAudition.presented?.id }
    #if DEBUG
    func requestLUTAuditionForCheck(_ asset: LUTAsset) { lutAudition.enter(asset, tile: UUID(), session: self) }
    var displayedLUTAuditionID: String? { lutAudition.mounted?.id }
    #endif
}

// Catalyst does not reliably forward the window's mouseMoved to a SwiftUI
// overlay inside a button. Register only live, non-interactive photo bounds
// with the inspector's local event monitor. They own no gesture or focus.
@MainActor private final class LUTPhotoAnchor {
    weak var view: LUTPhotoBounds?
}
final class LUTPhotoBounds: UIView {
    fileprivate weak var session: OpenFrameSession?
    fileprivate var asset: LUTAsset?
    fileprivate var tile = UUID()
    #if DEBUG
    var hoverCount = 0
    var swiftUIHits = 0
    var starHits = 0
    var assetID: String? { asset?.id }
    #endif

    /// UIView conversion includes the inspector scale and every scroll
    /// offset. Reject clipped ancestors, the grid's pinned heading and
    /// another UI surface above the scroll view.
    fileprivate func exclusion(_ point: CGPoint, in window: UIWindow) -> String? {
        var ancestor: UIView? = self
        var grid: UIScrollView?
        while let view = ancestor {
            guard !view.isHidden, view.alpha > 0.01 else { return "hidden ancestor" }
            let local = view.convert(point, from: window)
            if view.clipsToBounds && !view.bounds.contains(local) { return "clipped ancestor" }
            if let scroll = view as? UIScrollView {
                guard !scroll.isDragging, !scroll.isDecelerating else { return "scroll in progress" }
                if grid == nil {
                    guard local.y >= scroll.bounds.minY + 26 else { return "pinned group header" }
                    grid = scroll
                }
            }
            ancestor = view.superview
        }
        guard let grid else { return "not in grid" }
        guard let hit = window.hitTest(point, with: nil), hit === grid || hit.isDescendant(of: grid) else {
            return "grid obscured"
        }
        return nil
    }
}
private struct LUTPhotoMarker: UIViewRepresentable {
    let anchor: LUTPhotoAnchor
    let session: OpenFrameSession
    let asset: LUTAsset
    let tile: UUID
    func makeUIView(context: Context) -> LUTPhotoBounds {
        let view = LUTPhotoBounds()
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: LUTPhotoBounds, context: Context) {
        anchor.view = view
        if view.session !== session {
            view.session?.lutAudition.photos.remove(view)
            view.session = session
            session.lutAudition.photos.add(view)
        }
        view.asset = asset
        view.tile = tile
    }
    static func dismantleUIView(_ view: LUTPhotoBounds, coordinator: ()) {
        view.session?.lutAudition.depart(view.tile)
        view.session?.lutAudition.photos.remove(view)
    }
}

private struct LUTAuditionTile: ViewModifier {
    let session: OpenFrameSession
    let asset: LUTAsset
    @State private var tile = UUID()
    @State private var anchor = LUTPhotoAnchor()

    func body(content: Content) -> some View {
        content.overlay {
            GeometryReader { geo in
                Color.clear.contentShape(Rectangle())
                    .background { LUTPhotoMarker(anchor: anchor, session: session, asset: asset, tile: tile).allowsHitTesting(false) }
                    .onContinuousHover { phase in
                        if case .active(let point) = phase, LUTAuditionDwell.accepts(point, in: geo.size) {
                            #if DEBUG
                            anchor.view?.swiftUIHits &+= 1
                            #endif
                        } else {
                            session.lutAudition.leave(tile)
                        }
                    }
                    .accessibilityHidden(true)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in
            session.lutAudition.depart(tile)
        }
        .onDisappear { session.lutAudition.depart(tile) }
    }
}

private struct LUTAuditionScope: ViewModifier {
    let session: OpenFrameSession
    let active: Bool
    @Environment(AppServices.self) private var model
    @Environment(\.scenePhase) private var scene

    func body(content: Content) -> some View {
        content.background {
            if active && scene == .active {
                LUTAuditionWindow(controller: session.lutAudition, model: model)
                    .id(ObjectIdentifier(session))
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onChange(of: active) { _, _ in session.cancelLUTAudition() }
        .onChange(of: session.layer2.thumbnailChange) { _, _ in session.cancelLUTAudition() }
        .onChange(of: session.edit) { _, _ in session.cancelLUTAudition() }
        .onChange(of: scene) { _, _ in session.cancelLUTAudition() }
        .onReceive(NotificationCenter.default.publisher(for: UIWindow.didResignKeyNotification)) { _ in session.cancelLUTAudition() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in session.cancelLUTAudition() }
        // Catalyst can leave the logical UIWindow key while another Mac
        // window takes the keyboard. Do not leave a preview over that canvas.
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NSWindowDidResignKeyNotification"))) { _ in
            session.cancelLUTAudition()
        }
        .onReceive(NotificationCenter.default.publisher(for: LUTLibrary.changed)) { _ in session.cancelLUTAudition() }
        .onDisappear { session.cancelLUTAudition() }
    }
}

/// Only an inspector attached to the key window can arm the delay. Observe
/// disruptive input without consuming any event. If the native event API is
/// unavailable, stay on the normal canvas rather than risk a stuck preview.
private struct LUTAuditionWindow: UIViewRepresentable {
    let controller: LUTAudition
    let model: AppServices

    func makeUIView(context: Context) -> Sentinel {
        let view = Sentinel()
        view.controller = controller
        view.model = model
        return view
    }
    func updateUIView(_ view: Sentinel, context: Context) {}
    static func dismantleUIView(_ view: Sentinel, coordinator: ()) { view.stop() }

    final class Sentinel: UIView {
        weak var controller: LUTAudition?
        weak var model: AppServices?
        private var monitor: AnyObject?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard let window, let controller, let model, let cls: AnyClass = NSClassFromString("NSEvent") else { return }
            let selector = NSSelectorFromString("addLocalMonitorForEventsMatchingMask:handler:")
            guard let method = class_getClassMethod(cls, selector),
                  class_getClassMethod(cls, NSSelectorFromString("removeMonitor:")) != nil else { return }
            typealias Add = @convention(c) (AnyClass, Selector, UInt64, @escaping @convention(block) (AnyObject) -> AnyObject?) -> AnyObject?
            let add = unsafeBitCast(method_getImplementation(method), to: Add.self)
            // Mouse down and drag, keys and modifiers, scroll, magnify, swipe.
            let mask = [1, 3, 5, 6, 7, 9, 10, 12, 22, 25, 27, 30, 31].reduce(UInt64(0)) { $0 | (1 << $1) }
            monitor = add(cls, selector, mask) { [weak controller] event in
                MainActor.assumeIsolated {
                    guard let e = event as? NSObject else { return }
                    switch (e.value(forKey: "type") as? NSNumber)?.intValue {
                    case 1, 3: controller?.interrupt(preservingHover: true)
                    case 5: controller?.moved(e)
                    case 9: controller?.exited(e)
                    default: controller?.interrupt()
                    }
                }
                return event
            }
            if monitor != nil { controller.attach(self, window: window, model: model) }
        }
        func stop() {
            guard let monitor else { return }
            self.monitor = nil
            controller?.detach(self)
            guard let cls: AnyClass = NSClassFromString("NSEvent") else { return }
            let selector = NSSelectorFromString("removeMonitor:")
            if let method = class_getClassMethod(cls, selector) {
                typealias Remove = @convention(c) (AnyClass, Selector, AnyObject) -> Void
                unsafeBitCast(method_getImplementation(method), to: Remove.self)(cls, selector, monitor)
            }
        }
    }
}

@MainActor @Observable
final class LUTAudition {
    struct Request {
        let visit: UUID
        let input: LUTThumbnailInput
        var id: String { input.key.id }
    }
    struct Display {
        let visit: UUID
        let id: String
        let maxPixel: Int
        let image: CGImage
    }

    @ObservationIgnored private weak var window: UIWindow?
    @ObservationIgnored private weak var inspector: UIView?
    @ObservationIgnored private weak var model: AppServices?
    @ObservationIgnored fileprivate let photos = NSHashTable<LUTPhotoBounds>.weakObjects()
    @ObservationIgnored private weak var photo: LUTPhotoBounds?
    @ObservationIgnored private weak var trackedPhoto: LUTPhotoBounds?
    private(set) var hoveredAssetID: String?
    @ObservationIgnored private var dwell = LUTAuditionDwell()
    @ObservationIgnored private var pending: Task<Void, Never>?
    private(set) var request: Request?
    fileprivate(set) var presented: Display?
    #if DEBUG
    fileprivate(set) var mounted: Display?
    // The background-only routing test can provide the focus input for
    // one isolated window. A normal pointer check never sets this.
    @ObservationIgnored weak var focusFixture: NSObject?
    @ObservationIgnored private(set) var pointerMoves = 0
    @ObservationIgnored private(set) var lastRoute = "no local event"
    @ObservationIgnored private(set) var lastPoint: CGPoint?
    #endif
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func attach(_ view: UIView, window: UIWindow, model: AppServices) {
        inspector = view
        self.window = window
        self.model = model
    }

    func detach(_ view: UIView) {
        guard inspector === view else { return }
        inspector = nil
        window = nil
        model = nil
        interrupt()
    }

    fileprivate func exited(_ event: NSObject) {
        guard let trackedPhoto else { return }
        guard let window, let at = MacScrollMonitor.place(of: event, in: window),
              trackedPhoto.bounds.contains(trackedPhoto.convert(at, from: window)) else {
            interrupt()
            return
        }
        if !LUTAuditionDwell.accepts(trackedPhoto.convert(at, from: window), in: trackedPhoto.bounds.size) {
            interrupt(preservingHover: true)
        }
    }

    private func outside(_ reason: String) {
        #if DEBUG
        lastRoute = reason
        #endif
        if photo != nil || hoveredAssetID != nil { interrupt() }
    }

    private func isKey(_ native: NSObject) -> Bool {
        #if DEBUG
        if let focusFixture { return focusFixture === native }
        #endif
        return (native.value(forKey: "isKeyWindow") as? Bool) == true
    }

    fileprivate func moved(_ event: NSObject) {
        #if DEBUG
        pointerMoves &+= 1
        lastPoint = nil
        #endif
        guard let window, window.isKeyWindow, window.windowScene?.activationState == .foregroundActive,
              let inspector, inspector.window === window else { return outside("inactive inspector") }
        guard let at = MacScrollMonitor.place(of: event, in: window) else { return outside("window coordinate conversion") }
        #if DEBUG
        lastPoint = at
        #endif
        guard inspector.bounds.contains(inspector.convert(at, from: window)) else { return outside("outside inspector") }
        guard let host = event.value(forKey: "window") as? NSObject,
              host === MacDisplay.nsWindow(for: window) else { return outside("wrong native window") }
        guard isKey(host) else { return outside("native window not key") }
        guard host.value(forKey: "attachedSheet") == nil, window.rootViewController?.presentedViewController == nil
        else { return outside("modal presentation") }
        for view in photos.allObjects where view.window === window {
            let local = view.convert(at, from: window)
            guard view.bounds.contains(local) else { continue }
            if let reason = view.exclusion(at, in: window) { return outside(reason) }
            guard let page = view.session, page.lutAudition === self, let asset = view.asset else {
                return outside("detached photo")
            }
            // A star belongs to the tile even while it cancels the
            // picture preview. Keep its hit target alive through mouseDown.
            trackedPhoto = view
            if hoveredAssetID != asset.id { hoveredAssetID = asset.id }
            guard LUTAuditionDwell.accepts(local, in: view.bounds.size) else {
                #if DEBUG
                view.starHits &+= 1
                lastRoute = "favorite"
                #endif
                if photo != nil { interrupt(preservingHover: true) }
                return
            }
            #if DEBUG
            lastRoute = "photo"
            view.hoverCount &+= 1
            #endif
            dwell.moved()
            enter(asset, tile: view.tile, session: page, photo: view)
            return
        }
        outside("no photo")
    }

    private func clear() {
        photo = nil
        pending?.cancel()
        pending = nil
        if request != nil { request = nil }
        if presented != nil { presented = nil }
    }

    func interrupt(preservingHover: Bool = false) {
        if !preservingHover {
            trackedPhoto = nil
            if hoveredAssetID != nil { hoveredAssetID = nil }
        }
        dwell.interrupt(now: now)
        clear()
    }

    func depart(_ tile: UUID) {
        if trackedPhoto?.tile == tile { interrupt() }
        else { leave(tile) }
    }

    func leave(_ tile: UUID) {
        if dwell.leave(tile) { clear() }
    }

    func valid(_ page: OpenFrameSession, key: LUTThumbnailKey) -> Bool {
        guard let window, inspector?.window === window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive,
              let model, !model.exporter.isExporting, !MacExportRun.shared.isRunning,
              !MacBatchDevelop.shared.isRunning, model.router.sheets.isEmpty,
              model.router.inlineCrop == nil, model.router.cover == nil,
              case .develop(let current)? = model.router.path.last, current == key.frame,
              model.openSession(current) === page, page.isHeld, page.surface == .edit,
              !page.canvasCovered, !page.controlHeld, !page.edit.hdr, !page.isCatchingUp,
              !page.watermarkOverlayLive, page.alone == nil, page.toolPreview.active == nil,
              page.neutralPick == nil, page.repairPick == nil, page.watermarkPick == nil,
              !page.colourSampler.visible, !MaskTools.shared.aloneShown(page), MaskTools.shared.lit == nil,
              key.enabled, key.on, key.amount > 0, page.layer2.thumbnailSession == key.revision,
              page.layer2.thumbnailChange == key.change, page.layer2.adjustments == page.edit.drawnAdjustments,
              !page.layer2.isActive || page.layer2.finishedImage != nil,
              LUTLibrary.shared.present.contains(key.id), LUTRegistry.shared.entry(key.id)?.encoding == key.encoding
        else { return false }
        return true
    }

    func enter(_ asset: LUTAsset, tile: UUID, session: OpenFrameSession, photo: LUTPhotoBounds? = nil) {
        guard let visit = dwell.enter(tile, now: now, pointer: photo != nil) else { return }
        clear()
        guard let input = LUTThumbnailInput(session: session, asset: asset),
              valid(session, key: input.key) else { leave(tile); return }
        self.photo = photo
        pending = Task { [weak self, weak session] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, let session, dwell.ready(visit, now: now) else { return }
            guard valid(session, key: input.key) else { leave(tile); return }
            request = Request(visit: visit, input: input)
        }
    }
}

/// A display-only pass inside the same GeometryPicture as the edit. Render
/// the uncut picture at Layer2Picture's actual display size, once. A plain
/// GlassPicture with no taker cannot become the canvas's retained real pass.
struct LUTAuditionCanvas: View {
    let session: OpenFrameSession
    let pointSize: CGFloat
    let zoom: CGFloat
    let available: Bool
    @Environment(\.isSnapshot) private var snapshot
    @Environment(\.displayScale) private var scale
    @Environment(\.gamutProof) private var gamut

    var body: some View {
        let owner = session.lutAudition
        let px = max(64, Int((pointSize * scale / 64).rounded(.up)) * 64)
        let request = owner.request
        let eligible = available && !snapshot && request.map { owner.valid(session, key: $0.input.key) } == true
        ZStack {
            if eligible, let request, let output = owner.presented,
               output.visit == request.visit, output.maxPixel == px {
                GlassPicture(image: GamutProof.shared.proofed(output.image, gamut), contentMode: .fit)
                    .id(output.visit)
                    #if DEBUG
                    .onAppear { owner.mounted = output }
                    .onDisappear { if owner.mounted?.visit == output.visit { owner.mounted = nil } }
                    #endif
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
        .task(id: request?.visit) {
            guard let request else { return }
            guard eligible else { owner.leaveRequest(request.visit); return }
            let image = await LUTAuditionPass.shared.render(request.input, maxPixel: px)
            guard !Task.isCancelled, owner.request?.visit == request.visit else { return }
            guard let image, owner.valid(session, key: request.input.key) else {
                owner.leaveRequest(request.visit)
                return
            }
            owner.presented = .init(visit: request.visit, id: request.id, maxPixel: px, image: image)
        }
        .onChange(of: eligible) { _, valid in if !valid, let request { owner.leaveRequest(request.visit) } }
        .onChange(of: zoom) { _, _ in if let request { owner.leaveRequest(request.visit) } }
        .onChange(of: px) { _, _ in if let request { owner.leaveRequest(request.visit) } }
        .onDisappear { if let request { owner.leaveRequest(request.visit) } }
    }
}

private extension LUTAudition {
    func leaveRequest(_ visit: UUID) {
        if request?.visit == visit { interrupt() }
    }
}

/// No image retention between hovers and no table eviction from a real
/// render. Layer, watermark and colour order is exactly Layer2Work.run.
private final class LUTAuditionPass: @unchecked Sendable {
    static let shared = LUTAuditionPass()
    private let worker = LUTThumbnailQueue<CGImage>(limit: 0, bytes: 0)
    private let tables = LUTTableCache()

    func render(_ input: LUTThumbnailInput, maxPixel: Int) async -> CGImage? {
        await worker.read(input.key) { [self] ticket in
            guard let renderer = Layer2Renderer.shared,
                  let image = Layer2Work.image(of: input.picture, maxPixel: maxPixel),
                  !ticket.cancelled else { return nil }
            // Never amplify the work of a deep crop or retain a full render.
            let fitted = Layer2Renderer.fitted(width: image.width, height: image.height, maxPixel: maxPixel)
            guard fitted.0 * fitted.1 <= 12_000_000 else { return nil }
            defer { tables.drop() }
            guard let lut = Layer2LUTPass.resolve(input.adjustments, device: renderer.device, cache: tables),
                  LUTRegistry.shared.entry(input.key.id)?.encoding == input.key.encoding,
                  !ticket.cancelled else { return nil }
            do {
                let source = try renderer.source(image, maxPixel: maxPixel)
                guard !ticket.cancelled else { return nil }
                let local = try Layer2Work.local(input.layers, input.adjustments, renderer)
                guard !ticket.cancelled else { return nil }
                let (pass, _) = try renderer.image(source, input.adjustments, local: local, candidate: lut)
                guard !ticket.cancelled else { return nil }
                return (WatermarkComposite.onPage(pass, laid: input.marks.map {
                    .init(marks: $0, crop: input.key.crop)
                }), source.bytes)
            } catch { return nil }
        }
    }
}
