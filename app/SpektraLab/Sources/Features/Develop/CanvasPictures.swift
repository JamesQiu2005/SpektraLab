//  CanvasPictures.swift — one picture of the canvas in another's place, without a blink (2.5.0 DESIGN §13, M4).
//
//  A picture on the canvas is replaced where it stands: a decode for a new size, a develop landed, Edit's pass, the full
//  render's part on screen. Each new one is laid over the one it replaces and comes in over `CanvasMotion`'s time, the
//  old one whole under it, so nothing is ever between them. **A cut where the eye compares or a hand is on a control**:
//  holding the original and Compare (whose pictures are other views anyway), a slider on the move, a watermark's row
//  picked (its overlay and its developed self change places at once), a step of the history.
//
//  It holds nothing new at rest: the old picture is let go as the fade ends.

import QuartzCore
import SwiftUI

/// What the canvas's pictures ask as they change, and the one it shows: one a canvas, handed down by the environment.
@MainActor
final class CanvasPictures {
    private weak var session: OpenFrameSession?
    private var still = false
    private var calm = false
    /// The history's cursor and its last step as the last picture had them: a cursor moved with no new step is ⌘Z, ⇧⌘Z or
    /// Go to This Step.
    private var place: (cursor: Int, last: Int)?
    private var stepped = false
    /// The picture drawn now, as drawn (in HDR, its rendition): the base's (0), and Edit's pass over it (1).
    private var drawn: [Int: Image] = [:]

    func follow(_ session: OpenFrameSession?, still: Bool, calm: Bool, page: Bool = false) {
        self.session = session; self.still = still; self.calm = calm
        if page, session?.canvasPictures !== self { session?.canvasPictures = self }
    }

    /// The layer that draws the frame's develop, where it is drawn as the engine made it (no HDR, no proof of a gamut).
    weak var glass: GlassView?
    private var presentedAt = -1e9

    /// A held slider's picture on the glass at once, SwiftUI not asked (GlassPicture.swift). False where it has to be.
    func present(_ image: CGImage) -> Bool {
        guard glass?.present(image) == true else { return false }
        presentedAt = CACurrentMediaTime()
        return true
    }

    /// The time a new picture takes to come in; nil, a cut.
    func seconds(_ base: Double) -> Double? {
        if let shape = session?.historyShape {
            if let place, place.cursor != shape.cursorSeq || place.last != shape.lastSeq { stepped = place.last == shape.lastSeq }
            place = (shape.cursorSeq, shape.lastSeq)
        }
        // Pictures went by on the glass that SwiftUI never had: the one it would fade from is the one before the drag.
        if CACurrentMediaTime() - presentedAt < 0.4 { return nil }
        if still || stepped || session?.controlHeld == true || session?.watermarkPick != nil { return nil }
        return CanvasMotion.fade(base, reduce: calm)
    }

    func drew(_ image: Image, level: Int) { drawn[level] = image }
    func gone(level: Int) { drawn[level] = nil }
    /// The canvas has pixels of its frame, and which.
    var top: Image? { drawn[1] ?? drawn[0] }
}

private struct CanvasPicturesKey: EnvironmentKey { static let defaultValue: CanvasPictures? = nil }
extension EnvironmentValues {
    /// The canvas a picture is drawn on (`DevelopCanvas`); nil everywhere else, where a picture changes as it always did.
    var canvasPictures: CanvasPictures? {
        get { self[CanvasPicturesKey.self] }
        set { self[CanvasPicturesKey.self] = newValue }
    }
}

/// `content`, the picture of `source`: when the source changes, over the last one until it is whole. The same source drawn
/// again (a display pass, a headroom) changes in place. A picture of another shape is a cut: its edges are elsewhere.
struct CanvasDissolve<Content: View>: View {
    let source: CGImage
    var seconds = CanvasMotion.develop
    /// Whether a change of place is no reason to cut (the detail, whose part of the picture moves).
    var anyShape = false
    let content: Content
    @Environment(\.canvasPictures) private var pictures
    @State private var box = Box()
    @State private var ended = 0

    @MainActor private final class Box {
        var source: CGImage?
        var shown: Content?
        var under: Content?
        var fade: Double?
        var turn = 0

        /// Takes `now` as the picture shown; the one before stays under it where it is to fade.
        func take(_ now: CGImage, _ content: Content, anyShape: Bool, seconds: () -> Double?) {
            defer { source = now; shown = content }
            guard let was = source, was !== now else { return }
            let shape = abs(Double(was.width) / Double(max(was.height, 1)) / (Double(now.width) / Double(max(now.height, 1))) - 1) < 0.01
            fade = anyShape || shape ? seconds() : nil
            // A cut in the middle of a fade: whole at once, not the rest of the way with nothing under it.
            guard fade != nil else { if under != nil { under = nil; turn += 1 }; return }
            under = shown
            turn += 1
        }
        /// The fade `n` is over: the one under goes.
        func end(_ n: Int) -> Bool { guard n == turn, under != nil else { return false }; under = nil; return true }
    }

    var body: some View {
        if let pictures {
            let _ = ended
            let _ = box.take(source, content, anyShape: anyShape) { pictures.seconds(seconds) }
            let turn = box.turn
            ZStack {
                if let under = box.under { under }
                content.modifier(ComesIn(seconds: box.under == nil ? nil : box.fade) { if box.end(turn) { ended += 1 } }).id(turn)
            }
        } else {
            content
        }
    }
}

/// From nothing to whole over `seconds`; whole at once with none.
private struct ComesIn: ViewModifier {
    let seconds: Double?
    let done: () -> Void
    @State private var whole: Bool
    init(seconds: Double?, done: @escaping () -> Void) {
        self.seconds = seconds; self.done = done
        _whole = State(initialValue: seconds == nil)
    }
    func body(content: Content) -> some View {
        content.opacity(whole ? 1 : 0)
            // Its own, under the window's `.transaction` that lets no animation in (`MainWindowLayout.content`).
            .animation(.linear(duration: seconds ?? 0), value: whole)
            .task {
                guard let seconds, !whole else { return }
                whole = true
                try? await Task.sleep(for: .seconds(seconds + 0.03))
                done()
            }
    }
}

/// The last frame's picture while the next one's canvas is made (a canvas is a frame's: its zoom, its pictures and its
/// stages are never the next one's, 2.4.0 A2b). The next canvas lays it over its own ground, where it was, until its own
/// frame has pixels, then lets it fade: never the background between two photographs.
@MainActor
final class CanvasHandover {
    static let shared = CanvasHandover()

    struct Last {
        let picture: AnyView
        let rect: CGRect
    }

    private struct Kept {
        let frame: UUID
        weak var clock: CanvasClock?
        let room: CanvasRoom
        weak var pictures: CanvasPictures?
        let made: (AnyView) -> AnyView
    }
    private var kept: Kept?

    /// The page's canvas as its body is made: how its picture is drawn (Edit's crop), and by what.
    func keep(_ frame: UUID, clock: CanvasClock, room: CanvasRoom, pictures: CanvasPictures, made: @escaping (AnyView) -> AnyView) {
        kept = Kept(frame: frame, clock: clock, room: room, pictures: pictures, made: made)
    }

    /// What the canvas on the screen shows, for the canvas of another frame about to take its place.
    func last(before frame: UUID) -> Last? {
        guard let kept, kept.frame != frame, let clock = kept.clock, let image = kept.pictures?.top else { return nil }
        return Last(picture: kept.made(AnyView(image.resizable().aspectRatio(contentMode: .fit))), rect: clock.shown(in: kept.room))
    }

    /// The canvas is gone, and no other took its place.
    func leave(_ frame: UUID, clock: CanvasClock) { if kept?.frame == frame, kept?.clock === clock { kept = nil } }
}

struct HandedPicture: View {
    let last: CanvasHandover.Last
    let pictures: CanvasPictures
    let seconds: Double
    let done: () -> Void
    @State private var here = true

    var body: some View {
        last.picture.frame(width: last.rect.width, height: last.rect.height).position(x: last.rect.midX, y: last.rect.midY)
            .opacity(here ? 1 : 0)
            .animation(.linear(duration: seconds), value: here)
            .allowsHitTesting(false).accessibilityHidden(true)
            .task {
                let end = Date().addingTimeInterval(CanvasMotion.frameWaits)
                while pictures.top == nil, Date() < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(8)) }
                here = false
                try? await Task.sleep(for: .seconds(seconds + 0.03))
                done()
            }
    }
}

/// The full render's note at the canvas's top left. **"Full size" goes by itself**, as the zoom's readout does (the owner,
/// 2026-12-24): there when a render becomes ready, a second later gone, and not again for a pan. Its progress, its wait and
/// its failure stay for as long as they are so.
struct FullSizeNote: View {
    let words: String
    let leaves: Bool
    @State private var gone = false

    var body: some View {
        Text(words)
            .font(Theme.Font.ui(12, .medium)).padding(8)
            // White on the dark capsule whatever the appearance (Light Mode, the Mac's and window's).
            .foregroundStyle(Color.white)
            .background(.black.opacity(0.7), in: Capsule()).padding(8)
            .opacity(gone ? 0 : 1)
            .animation(.linear(duration: gone ? CanvasMotion.readoutFade : 0.06), value: gone)
            .allowsHitTesting(false)
            .accessibilityHidden(gone)
            .task(id: leaves) {
                gone = false
                guard leaves else { return }
                try? await Task.sleep(for: .seconds(CanvasMotion.readoutStays))
                if !Task.isCancelled { gone = true }
            }
    }
}

/// The zoom, as a percentage of the original's pixels: there while it changes and a second after, then gone.
struct ZoomReadout: View {
    let clock: CanvasClock
    /// The zoom at which one of the original's pixels is one of the screen's.
    let own: CGFloat
    /// The largest zoom: what a pinch past it says too, whose rubber band is on its way back there.
    let top: CGFloat
    @State private var shown = false
    @State private var changed = Date.distantPast
    @State private var leaving: Task<Void, Never>?

    static func words(_ zoom: CGFloat, own: CGFloat) -> String {
        abs(zoom - 1) < 0.004 ? L("Fit") : "\(Int((zoom / max(own, 0.0001) * 100).rounded())) %"
    }

    var body: some View {
        let zoom = clock.now.zoom
        Text(Self.words(min(zoom, top), own: own))
            .font(Theme.Font.ui(12, .medium)).monospacedDigit().fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(minWidth: 64)
            // White on the dark capsule whatever the appearance, as the canvas's other notes.
            .foregroundStyle(Color.white)
            .background(.black.opacity(0.7), in: Capsule())
            .padding(.bottom, 14)
            .opacity(shown ? 1 : 0)
            .animation(.linear(duration: shown ? 0.06 : CanvasMotion.readoutFade), value: shown)
            .allowsHitTesting(false)
            // The canvas says its zoom itself (`zoomText`); this is the same number for the eye.
            .accessibilityHidden(true)
            .accessibilityIdentifier("canvas.zoom")
            .onChange(of: zoom) { _, _ in
                changed = Date()
                guard !shown else { return }
                shown = true
                leaving?.cancel()
                leaving = Task { @MainActor in
                    while !Task.isCancelled {
                        let left = CanvasMotion.readoutStays - Date().timeIntervalSince(changed)
                        guard left > 0 else { break }
                        try? await Task.sleep(for: .seconds(left))
                    }
                    if !Task.isCancelled { shown = false }
                }
            }
    }
}
