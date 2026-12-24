//  RepairStage.swift — 修复 over the picture: every repair of the picked layer outlined where it is, the picked one with its
//  donor beside it, and the pointer's acts on them.
//
//  **The drawing**: a ring for a spot, the band for a line, dark under light so it shows on any ground; the picked repair
//  in the accent, its donor's outline (the same shape, `shift` away) in white with a cross, a line joining the two. A
//  donor the picture's cut refuses is drawn dashed in `Theme.danger` where the pointer has it, with the reason beside it.
//  Lines are 1.25–3 view points and handles 11 round at every zoom.
//
//  **The pointer**: a click on a repair picks it, elsewhere with 除尘 (圆点) adds a spot of 大小 there; a drag on the picked
//  repair moves it with its donor, on its donor moves the donor, on another repair picks and moves that; with 除划痕 (笔画)
//  a drag lays a line along it, and only the picked pair's two handles move — a second stroke may begin on the first.
//  Each is one step of Undo, made when the pointer lifts (`RepairActs`): nothing is written while it moves.
//
//  **One mapping, and no memory of the view** (`RepairPlacement`): the canvas hands the picture's rect as drawn (`shown`) and
//  the matrix to S (`toS`) at every frame, an animated zoom's too; everything here is a function of those two and of S.
//  What a drag holds between two events (`RepairDrag`) is in S.
//
//  **A clone's preview**: the film is not developed again while Repair owns the canvas (DESIGN 2.5.0 §1), so while the
//  picked clone waits for its develop, or is dragged, the page's own picture is drawn from the donor through the clone's
//  edge (`RepairPass.coverage`) in its place. It is the picture the page has, moved: the grain is the donor's print, and a
//  repair between the two is not in it. The develop replaces it. Not drawn where the canvas shows more than that
//  picture (Edit's adjustments or a watermark on it, HDR): the donor would then be of another picture than its ground.

import SwiftUI
import UIKit

struct RepairStage: View {
    let session: OpenFrameSession
    let source: PixelSize
    let shown: CGRect
    let area: CGSize
    let toS: MaskMatrix
    @Environment(AppServices.self) private var model
    @State private var drag: RepairDrag?
    /// Resets where the system takes the press away: `onEnded` is not told.
    @GestureState private var pressing = false
    private var tools: RepairTools { .shared }

    private static let threshold: CGFloat = 4

    var body: some View {
        let place = RepairPlacement(shown: shown, toS: toS, source: source)
        let layer = session.pickedRepairLayer
        let inside = session.repairInside
        let moving: (mark: any RepairMark, allowed: Bool)? = { if case .move(let m)? = drag { m.result(source: source, inside: inside) } else { nil } }()
        let pickedMark = moving?.mark ?? session.pickedRepair
        ZStack(alignment: .topLeading) {
            if let pickedMark, pickedMark.mode == .clone, moving != nil || session.repairsPending > 0, moving?.allowed != false,
               let picture = previewPicture(place) {
                Canvas { ctx, _ in Self.preview(pickedMark, picture, place, into: &ctx) }
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            if let layer, tools.outlines {
                Outlines(layer: layer, picked: pickedMark?.id, shown: shown, area: area, toS: toS, source: source).equatable()
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            if let pickedMark, tools.outlines || moving != nil {
                let r = RepairPass.Repair(pickedMark)
                let allowed = moving?.allowed ?? (pickedMark.shift.map { RepairPass.donorFits(r, shift: $0, source: source, inside: inside) } ?? true)
                Canvas { ctx, _ in Self.pair(r, place, allowed: allowed, into: &ctx) }
                    .allowsHitTesting(false).accessibilityHidden(true)
                if !allowed { refusal(r, place) }
                handles(r, place)
            }
            if case .stroke(let points)? = drag, points.count > 1 {
                Path { p in p.addLines(points.map(place.toView)) }
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .allowsHitTesting(false)
            }
            Color.clear
                .frame(width: shown.width, height: shown.height)
                .contentShape(Rectangle())
                .position(x: shown.midX, y: shown.midY)
                .gesture(pointer(place))
                .accessibilityLabel(L("Repairs on the picture"))
                .accessibilityIdentifier("repair.canvas")
        }
        .coordinateSpace(name: "repair.stage")
        .frame(width: area.width, height: area.height)
        .clipped()
        .onHover { inside in if inside { MacCursor.arrow() } }
        .onChange(of: pressing) { _, on in if !on { drag = nil } }
        #if DEBUG
        .task(id: "\(shown)|\(area)|\(toS.key)") { RepairStageProbe.placed = (session.frameID, shown, area, toS) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { RepairStageProbe.frame = $0 }
        #endif
    }

    // MARK: the pointer

    private func pointer(_ place: RepairPlacement) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("repair.stage"))
            .updating($pressing) { _, on, _ in on = true }
            .onChanged { g in moved(g, place) }
            .onEnded { g in
                moved(g, place)
                defer { drag = nil }
                #if DEBUG
                RepairStageProbe.press = (g.startLocation, g.location)
                #endif
                lifted(at: g.location, place)
            }
    }

    private func moved(_ g: DragGesture.Value, _ place: RepairPlacement) {
        let now = place.toSource(g.location)
        switch drag {
        case nil:
            drag = .pressed(at: place.toSource(g.startLocation))
            fallthrough
        case .pressed:
            guard case .pressed(let from)? = drag, hypot(g.translation.width, g.translation.height) > Self.threshold else { return }
            drag = taken(from, now, place)
        case .stroke(var points):
            guard let last = points.last.map(place.toView), hypot(g.location.x - last.x, g.location.y - last.y) >= Self.threshold else { return }
            points.append(now)
            drag = .stroke(points)
        case .move(var m):
            m.now = now
            drag = .move(m)
        }
    }

    /// What a press at `from` (S), now moved to `now`, has hold of.
    private func taken(_ from: MaskPoint, _ now: MaskPoint, _ place: RepairPlacement) -> RepairDrag? {
        let p = place.toView(from), stroke = tools.tool == .scratches
        if let picked = session.pickedRepair, let grip = place.grip(p, of: .init(picked), body: !stroke) {
            return .move(RepairMove(base: picked, grip: grip, from: from, now: now))
        }
        if stroke { return .stroke([from, now]) }
        if let layer = session.pickedRepairLayer, let id = place.hit(p, in: layer), let mark = layer.mark(id) {
            session.selectRepair(id)
            return .move(RepairMove(base: mark, grip: .destination, from: from, now: now))
        }
        return .pressed(at: from)
    }

    private func lifted(at p: CGPoint, _ place: RepairPlacement) {
        guard let layer = session.pickedRepairLayer else { return }
        switch drag {
        case nil: return
        case .pressed(let from)?:
            // A press that went nowhere it could take hold of (a drag on bare picture with 除尘) adds nothing.
            let start = place.toView(from)
            guard hypot(p.x - start.x, p.y - start.y) <= Self.threshold else { return }
            if let picked = session.pickedRepair, place.grip(p, of: .init(picked), body: true) != nil { return }
            if let id = place.hit(p, in: layer) { session.selectRepair(id); return }
            session.repairSelection = nil
            if tools.tool == .dust, shown.contains(p) { session.addRepair(spot: from) }
        case .stroke(var points)?:
            points.append(place.toSource(p))
            // At most 64 points along it, evenly picked.
            if points.count > 64 { let k = Double(points.count - 1) / 63; points = (0..<64).map { points[Int((Double($0) * k).rounded())] } }
            session.repairSelection = nil
            session.addRepair(line: points)
        case .move(let m)?:
            let (mark, allowed) = m.result(source: source, inside: session.repairInside)
            guard allowed else { return }
            session.changePickedRepair { now in
                guard now.id == mark.id else { return }
                // Where the drag left it; everything else as it is.
                if m.grip == .donor { now.shift = mark.shift } else { now.place(as: mark) }
            }
        }
    }

    // MARK: the drawing

    /// The repairs that are not picked: drawn again only where one of them, or the picture's place, moved — never for a
    /// drag of the picked one (a full layer's outlines are 3 ms of a Debug build's frame).
    private struct Outlines: View, Equatable {
        let layer: RepairLayer
        let picked: UUID?
        let shown: CGRect
        let area: CGSize
        let toS: MaskMatrix
        let source: PixelSize
        nonisolated static func == (a: Outlines, b: Outlines) -> Bool {
            a.shown == b.shown && a.area == b.area && a.picked == b.picked && a.toS == b.toS && a.source == b.source
                && a.layer.spots == b.layer.spots && a.layer.lines == b.layer.lines
        }
        var body: some View {
            Canvas { ctx, _ in
                RepairStage.outlines(layer, except: picked, RepairPlacement(shown: shown, toS: toS, source: source),
                                     visible: CGRect(origin: .zero, size: area), into: &ctx)
            }
        }
    }

    private static func path(_ s: RepairShape, least: CGFloat) -> Path {
        let r = max(s.radius, least)
        guard s.points.count > 1 else {
            let c = s.points.first ?? .zero
            return Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        }
        // The band's two edges and its ends.
        return Path { $0.addLines(s.points) }.strokedPath(StrokeStyle(lineWidth: 2 * r, lineCap: .round, lineJoin: .round))
    }

    /// Dark under light: a ring shows on a white sky and in a black shadow alike.
    private static func stroke(_ path: Path, _ color: Color, width: CGFloat = 1.25, dash: [CGFloat] = [], into ctx: inout GraphicsContext) {
        ctx.stroke(path, with: .color(.black.opacity(0.6)), style: StrokeStyle(lineWidth: width + 1.75, lineCap: .round, lineJoin: .round, dash: dash))
        ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash))
    }

    /// Every repair but the picked one, in one path: a find's thousand rings are two strokes a frame.
    static func outlines(_ layer: RepairLayer, except picked: UUID?, _ place: RepairPlacement, visible: CGRect, into ctx: inout GraphicsContext) {
        #if DEBUG
        let began = DispatchTime.now().uptimeNanoseconds
        defer { RepairStageProbe.drew(.outlines, since: began) }
        #endif
        var all = Path()
        func add(_ m: any RepairMark, least: CGFloat) {
            let s = place.shape(.init(m)), r = max(s.radius, least) + 3
            guard s.points.contains(where: { visible.insetBy(dx: -r, dy: -r).contains($0) }) || s.points.count > 1 else { return }
            all.addPath(path(s, least: least))
        }
        for s in layer.spots where s.id != picked { add(s, least: 3) }
        for l in layer.lines where l.id != picked { add(l, least: 2) }
        stroke(all, .white.opacity(0.9), into: &ctx)
    }

    /// The picked repair, its donor, and the line that joins them.
    static func pair(_ r: RepairPass.Repair, _ place: RepairPlacement, allowed: Bool, into ctx: inout GraphicsContext) {
        #if DEBUG
        let began = DispatchTime.now().uptimeNanoseconds
        defer { RepairStageProbe.drew(.pair, since: began) }
        #endif
        let here = place.shape(r), least: CGFloat = r.points.count > 1 ? 2 : 3
        if let shift = r.shift {
            let donor = place.shape(r, by: shift), ink = allowed ? Color.white.opacity(0.95) : Theme.danger, dash: [CGFloat] = allowed ? [] : [5, 4]
            let a = here.anchor, b = donor.anchor, l = hypot(b.x - a.x, b.y - a.y)
            // From one outline's edge to the other's, for a spot; between the handles, for a line.
            let from = r.points.count > 1 ? 4 : max(here.radius, least), to = r.points.count > 1 ? 6 : max(donor.radius, least)
            if l > from + to + 1 {
                let u = CGPoint(x: (b.x - a.x) / l, y: (b.y - a.y) / l)
                stroke(Path { p in
                    p.move(to: CGPoint(x: a.x + u.x * from, y: a.y + u.y * from))
                    p.addLine(to: CGPoint(x: b.x - u.x * to, y: b.y - u.y * to))
                }, ink.opacity(0.85), width: 1, dash: dash, into: &ctx)
            }
            stroke(path(donor, least: least), ink, width: 1.5, dash: dash, into: &ctx)
            // The donor's cross: what its pixels are taken about.
            stroke(Path { p in
                p.move(to: CGPoint(x: b.x - 4, y: b.y)); p.addLine(to: CGPoint(x: b.x + 4, y: b.y))
                p.move(to: CGPoint(x: b.x, y: b.y - 4)); p.addLine(to: CGPoint(x: b.x, y: b.y + 4))
            }, ink, width: 1.25, into: &ctx)
        }
        stroke(path(here, least: least), Theme.accent, width: 2, into: &ctx)
        if r.points.count > 1 {
            let a = here.anchor, dot = Path(ellipseIn: CGRect(x: a.x - 4, y: a.y - 4, width: 8, height: 8))
            ctx.fill(dot, with: .color(Theme.accent))
            ctx.stroke(dot, with: .color(.black.opacity(0.6)), lineWidth: 1)
        }
    }

    /// Why the pair cannot be left here, under the donor.
    private func refusal(_ r: RepairPass.Repair, _ place: RepairPlacement) -> some View {
        let s = place.shape(r, by: r.shift ?? RepairShift(0, 0)), a = s.anchor
        let y = a.y + (s.points.count > 1 ? 0 : s.radius) + 22
        return Text(L("Outside the picture"))
            .font(Theme.Font.ui(12, .medium)).foregroundStyle(Color.white).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.7), in: Capsule())
            .fixedSize()
            .position(x: min(max(a.x, 90), max(area.width - 90, 90)), y: min(max(y, 16), max(area.height - 16, 16)))
            .allowsHitTesting(false)
            .accessibilityIdentifier("repair.refused")
    }

    /// The pair for VoiceOver and the checks: each half where it is drawn, moved a pixel of the photograph at a time.
    private func handles(_ r: RepairPass.Repair, _ place: RepairPlacement) -> some View {
        let there = place.shape(r).anchor, donor = r.shift.map { place.shape(r, by: $0).anchor }
        return ZStack(alignment: .topLeading) {
            handle(L("Repair", as: "the layer kind"), .destination, at: there, id: "repair.destination")
            if let donor { handle(L("Repair source"), .donor, at: donor, id: "repair.source") }
        }
        .frame(width: area.width, height: area.height)
        .allowsHitTesting(false)
    }

    private func handle(_ label: String, _ grip: RepairGrip, at p: CGPoint, id: String) -> some View {
        Color.clear.frame(width: 22, height: 22).position(p)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAction(named: L("Move left")) { session.nudgeRepair(grip, -1, 0) }
            .accessibilityAction(named: L("Move right")) { session.nudgeRepair(grip, 1, 0) }
            .accessibilityAction(named: L("Move up")) { session.nudgeRepair(grip, 0, -1) }
            .accessibilityAction(named: L("Move down")) { session.nudgeRepair(grip, 0, 1) }
            .accessibilityIdentifier(id)
    }

    // MARK: a clone's preview

    struct PreviewPicture {
        var image: CGImage
        /// The picture's unit square → the view: Edit's crop, the zoom and the pan (affine: the picture is already the
        /// finished canvas, whatever took S to it).
        var toView: CGAffineTransform
    }

    private func previewPicture(_ place: RepairPlacement) -> PreviewPicture? {
        guard let frame = session.frame, !session.edit.finishedActs(isComposite: frame.isComposite),
              HDRLook.of(session.filmedEdit, session.hdr) == nil, let image = session.developedCGImage,
              let finished = model.finishedToSource(frame, edit: session.edit) else { return nil }
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let s = finished.apply(CGPoint(x: x, y: y))
            return place.toView(MaskPoint(Double(s.x), Double(s.y)))
        }
        let o = at(0, 0), x = at(1, 0), y = at(0, 1)
        return PreviewPicture(image: image, toView: CGAffineTransform(a: x.x - o.x, b: x.y - o.y, c: y.x - o.x, d: y.y - o.y, tx: o.x, ty: o.y))
    }

    static func preview(_ mark: any RepairMark, _ picture: PreviewPicture, _ place: RepairPlacement, into ctx: inout GraphicsContext) {
        #if DEBUG
        let began = DispatchTime.now().uptimeNanoseconds
        defer { RepairStageProbe.drew(.preview, since: began) }
        #endif
        let r = RepairPass.Repair(mark)
        guard let shift = r.shift else { return }
        let here = place.shape(r), a = here.anchor, b = place.shape(r, by: shift).anchor, R = here.radius
        guard R > 0.5 else { return }
        ctx.drawLayer { layer in
            layer.opacity = min(max(r.opacity, 0), 1)
            layer.clipToLayer { mask in edge(here, feather: r.feather, into: &mask) }
            // The picture carried from the donor to the repair.
            layer.translateBy(x: a.x - b.x, y: a.y - b.y)
            layer.concatenate(picture.toView)
            layer.draw(Image(decorative: picture.image, scale: 1), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    /// The clone's coverage (`RepairPass.coverage`) painted as a mask: a radial gradient for a spot, nested bands for a line.
    private static func edge(_ s: RepairShape, feather: Double, into mask: inout GraphicsContext) {
        let R = Double(s.radius), n = 12
        func cover(_ d: Double) -> Double { RepairPass.coverage(d, radius: R, feather: feather) }
        guard s.points.count > 1 else {
            guard let c = s.points.first else { return }
            let reach = R + 0.5
            let stops = (0...n).map { i in let u = Double(i) / Double(n); return Gradient.Stop(color: .white.opacity(cover(u * reach)), location: u) }
            mask.fill(Path(ellipseIn: CGRect(x: c.x - reach, y: c.y - reach, width: 2 * reach, height: 2 * reach)),
                      with: .radialGradient(Gradient(stops: stops), center: c, startRadius: 0, endRadius: reach))
            return
        }
        let line = Path { $0.addLines(s.points) }
        var under = 0.0
        for i in stride(from: n, through: 1, by: -1) {
            // From the outside in: each band brings what is under it up to the coverage at its middle.
            let outer = R * Double(i) / Double(n), want = cover(R * (Double(i) - 0.5) / Double(n))
            let a = under < 1 ? (want - under) / (1 - under) : 0
            guard a > 0 else { continue }
            mask.stroke(line, with: .color(.white.opacity(a)), style: StrokeStyle(lineWidth: 2 * outer, lineCap: .round, lineJoin: .round))
            under = want
        }
    }
}

#if DEBUG
/// What `MacRepairCheck` reads of the stage: where it was last handed the picture, and what a frame of it cost.
@MainActor
enum RepairStageProbe {
    static var placed: (frame: UUID, shown: CGRect, area: CGSize, toS: MaskMatrix)?
    /// The stage in its window, for a check's pointer.
    static var frame: CGRect?
    /// The last press as the stage was given it, in its own points (a mouse's place is the Mac's, not the check's wish).
    static var press: (from: CGPoint, to: CGPoint)?
    enum Part: String, CaseIterable { case outlines, pair, preview }
    nonisolated(unsafe) static var millis: [Part: [Double]] = [:]
    nonisolated static func drew(_ part: Part, since began: UInt64) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6
        if (millis[part]?.count ?? 0) < 20_000 { millis[part, default: []].append(ms) }
    }
}
#endif
