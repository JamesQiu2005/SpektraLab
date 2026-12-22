#if targetEnvironment(macCatalyst)
import SwiftUI
import CoreImage
import UniformTypeIdentifiers

/// A separate draft of the original scan. Never feed the simulated film render
/// back into the inversion or replace the photograph's existing Develop edit.
struct RawNegativeEditor: View {
    struct Input: Identifiable {
        let id: UUID
        let name: String
        let url, library: URL
    }

    let input: Input
    let isCurrent: @MainActor @Sendable () -> Bool
    @Environment(\.dismiss) private var dismissSheet
    // On Catalyst dismiss() can clear the SwiftUI item while leaving the
    // native sheet open. Target only this editor's presentation, even when
    // other windows are editing a different photograph.
    @State private var anchor = Anchor()

    @MainActor private final class Anchor {
        weak var controller: UIViewController?
    }

    private struct SheetAnchor: UIViewControllerRepresentable {
        let anchor: Anchor
        func makeUIViewController(context: Context) -> UIViewController {
            let controller = UIViewController()
            anchor.controller = controller
            return controller
        }
        func updateUIViewController(_ controller: UIViewController, context: Context) {}
    }

    private func dismiss() {
        guard let controller = anchor.controller, controller.presentingViewController != nil else {
            dismissSheet()
            return
        }
        controller.dismiss(animated: true)
    }

    @State private var renderer = Renderer()
    @State private var session: RawNegativeSession?
    @State private var saved: Data?
    @State private var image: CGImage?
    @State private var drawnTurns = 0
    @State private var sliding = false
    @State private var busy = true
    @State private var openAttempt = 0
    @State private var dirty = false
    @State private var pickingFolder = false
    @State private var discard = false
    @State private var compare = false
    @State private var message: String?
    @State private var job: Task<Void, Never>?
    @State private var zoomPoint: CGPoint?
    @GestureState private var drag: CGRect?
    @State private var tone = Tone()

    private struct Tone: Equatable, Sendable {
        var gamma: Float = 0.65
        var balance = SIMD3<Float>.zero
    }

    private actor Renderer {
        let context = CIContext(options: [.cacheIntermediates: false])

        func open(_ input: Input, data: Data?) throws -> RawNegativeSession {
            try RawNegativeSession(frameID: input.id, source: RawNegative(input.url), saved: data)
        }

        func selecting(_ box: RawNegative.Region, in session: RawNegativeSession) throws -> RawNegativeSession {
            var result = session
            try result.select(box)
            return result
        }

        func export(_ session: RawNegativeSession, source: URL, in folder: URL) throws -> URL {
            try MacExportRun.exportPositive(session, source: source, in: folder)
        }

        func render(_ session: RawNegativeSession, original: Bool, tone: Tone?) throws -> CGImage {
            try Task.checkCancellation()
            let size = session.sourceSize
            let step = max(1, Int(ceil(max(size.width, size.height) / 2400)))
            let frame: CIImage
            if let tone, let edit = session.adjustment, !original {
                frame = try session.preview(gamma: tone.gamma, span: edit.span, balanceEV: tone.balance, step: step)
            } else {
                frame = try session.image(original: original, step: step)
            }
            try Task.checkCancellation()
            guard let cg = context.createCGImage(frame, from: frame.extent, format: .RGBA8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else {
                throw RawNegative.SampleError.invalid
            }
            return cg
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                Button(L("Close")) { if dirty { discard = true } else { dismiss() } }
                    .disabled(busy && session != nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Colour negative")).font(.headline)
                    Text(verbatim: input.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if session != nil {
                    if busy { ProgressView().controlSize(.small) }
                    Button(L("Export 16-bit TIFF")) { pickingFolder = true }
                        .disabled(busy || sliding || compare || session?.adjustment == nil)
                        .accessibilityIdentifier("negative.export")
                    let canSave = dirty && !busy && !sliding && session?.adjustment != nil
                    Button(action: save) {
                        Text(L("Save draft")).font(.callout.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .foregroundStyle(Color.black)
                            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain).opacity(canSave ? 1 : 0.45).disabled(!canSave)
                    .accessibilityIdentifier("negative.save")
                }
            }
            if session == nil {
                opening
            } else {
                controls
            }
        }
        .padding(20).background(Theme.background).tint(Theme.accent)
        .background { SheetAnchor(anchor: anchor) }
        .interactiveDismissDisabled(dirty || busy)
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            guard let session, !busy else { return }
            busy = true
            message = nil
            Task {
                defer { busy = false }
                do {
                    let folder = try result.get()
                    let file = try await renderer.export(session, source: input.url, in: folder)
                    message = L("Exported \(file.lastPathComponent)")
                } catch {
                    message = L("Could not export the positive TIFF. Check the destination and available space.")
                }
            }
        }
        .confirmationDialog(L("Discard negative changes?"), isPresented: $discard) {
            Button(L("Discard"), role: .destructive) { dismiss() }
            Button(L("Cancel"), role: .cancel) {}
        }
        .task(id: openAttempt) {
            guard session == nil else { return }
            busy = true
            message = nil
            do {
                guard isCurrent() else { throw RawNegativeDrafts.Failure.detached }
                let path = RawNegativeDrafts.url(beside: input.library, id: input.id)
                let data = try await RawNegativeDrafts.shared.read(path)
                let opened = try await renderer.open(input, data: data)
                try Task.checkCancellation()
                guard isCurrent() else { throw RawNegativeDrafts.Failure.detached }
                saved = data
                session = opened
                syncTone()
                redraw()
            } catch is CancellationError { return }
            catch RawNegativeDrafts.Failure.detached {
                message = L("This photo has moved or left the library. Close this window and reopen the photo from the library.")
            } catch RawNegativeSession.Failure.differentScan {
                message = L("Restore the original scan, then try again. This draft belongs to a different file and has been kept unchanged.")
            } catch RawNegative.SampleError.missingScanProfile {
                message = L("This TIFF has no embedded colour profile. Export a new 16-bit copy from the scanner software with sRGB or linear sRGB embedded.")
            } catch RawNegative.SampleError.unsupported where RawNegative.isTIFF(input.url) {
                message = L("Choose a single opaque 16-bit RGB TIFF with an embedded sRGB or linear sRGB profile.")
            } catch {
                message = RawNegative.isTIFF(input.url) ? L("Could not open this scan or its negative draft.")
                    : L("Could not open this RAW or its negative draft.")
            }
            busy = false
        }
        .onDisappear { job?.cancel() }
    }

    private var opening: some View {
        VStack(spacing: 14) {
            if busy {
                ProgressView()
            } else if let message {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 34)).foregroundStyle(Theme.accent)
                Text(L("Cannot Open Negative")).font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 320)
                if isCurrent() {
                    Button(L("Try Again")) { openAttempt += 1 }
                        .buttonStyle(.borderedProminent).tint(Theme.accent).foregroundStyle(Color.black)
                        .accessibilityIdentifier("negative.retry")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var controls: some View {
        canvas
        HStack(spacing: 20) {
            Button { change { $0.undo() } } label: { Label(L("Undo"), systemImage: "arrow.uturn.backward") }
                .disabled(session?.canUndo != true)
            Button { change { $0.redo() } } label: { Label(L("Redo"), systemImage: "arrow.uturn.forward") }
                .disabled(session?.canRedo != true)
            Spacer()
            Button { zoomPoint = zoomPoint == nil ? CGPoint(x: 0.5, y: 0.5) : nil } label: {
                Label(zoomPoint == nil ? L("Zoom") : L("Fit"), systemImage: zoomPoint == nil ? "plus.magnifyingglass" : "minus.magnifyingglass")
            }
            Button { change { $0.turn(clockwise: true) } } label: {
                Label(L("Rotate clockwise"), systemImage: "rotate.right")
            }
            Spacer()
            Toggle(L("Original"), isOn: $compare).toggleStyle(.button)
                .disabled(session?.adjustment == nil)
                .onChange(of: compare) { redraw() }
        }
        .labelStyle(.iconOnly).disabled(session == nil || busy)
        if let message {
            Text(message).foregroundStyle(Theme.accent).font(.callout)
        } else {
            Text(L("Drag across clear film beside the picture. Double-click to zoom."))
                .font(.callout).foregroundStyle(.secondary)
        }
        if session?.adjustment != nil {
            Grid(horizontalSpacing: 16, verticalSpacing: 6) {
                control(L("Film gamma"), $tone.gamma, 0.2...1.5)
                control(L("Red"), $tone.balance.x, -2...2)
                control(L("Green"), $tone.balance.y, -2...2)
                control(L("Blue"), $tone.balance.z, -2...2)
            }
            .disabled(busy || compare)
        }
        Text(L("Saved separately from Develop. Your original and other edits stay unchanged."))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func control(_ name: String, _ value: Binding<Float>, _ range: ClosedRange<Float>) -> some View {
        GridRow {
            Text(name).gridColumnAlignment(.leading)
            Slider(value: value, in: range, onEditingChanged: { editing in
                sliding = editing
                if !editing { commitTone() }
            }).accessibilityLabel(name)
            Text(verbatim: String(format: "%.2f", value.wrappedValue)).monospacedDigit().frame(width: 60)
        }
        .font(.callout)
        .onChange(of: value.wrappedValue) {
            if !sliding { commitTone() }
            redraw()
        }
    }

    private var canvas: some View {
        GeometryReader { proxy in
            let area = CGRect(origin: .zero, size: proxy.size)
            if let image, let session {
                let fit = min(area.width / CGFloat(image.width), area.height / CGFloat(image.height))
                let factor = fit * (zoomPoint == nil ? 1 : 5)
                let size = CGSize(width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
                let anchor = zoomPoint ?? CGPoint(x: 0.5, y: 0.5)
                let shown = CGRect(x: area.midX - anchor.x * size.width, y: area.midY - anchor.y * size.height,
                                   width: size.width, height: size.height)
                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1).resizable().frame(width: size.width, height: size.height)
                        .position(x: shown.midX, y: shown.midY)
                    if let region = session.adjustment?.box, compare, drag == nil {
                        let box = outline(region, session: session, shown: shown)
                        Rectangle().stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
                            .frame(width: box.width, height: box.height).position(x: box.midX, y: box.midY)
                            .allowsHitTesting(false)
                    }
                    if let drag {
                        Rectangle().fill(Theme.accent.opacity(0.15)).overlay(Rectangle().stroke(Theme.accent, lineWidth: 1.5))
                            .frame(width: drag.width, height: drag.height).position(x: drag.midX, y: drag.midY)
                    }
                }
                .frame(width: area.width, height: area.height, alignment: .topLeading).clipped().contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 2).updating($drag) { value, box, _ in
                    box = Self.rect(value)
                }.onEnded { pick(Self.rect($0), shown: shown, area: area, session: session) })
                .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { tap in
                    guard shown.contains(tap.location) else { return }
                    zoomPoint = zoomPoint == nil ? CGPoint(x: (tap.location.x - shown.minX) / shown.width,
                                                           y: (tap.location.y - shown.minY) / shown.height) : nil
                })
                .allowsHitTesting(!busy && drawnTurns == session.quarterTurns)
                .accessibilityIdentifier("negative.canvas")
            }
        }
        .background(Color.black.opacity(0.32)).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func outline(_ box: RawNegative.Region, session: RawNegativeSession, shown: CGRect) -> CGRect {
        let turn = MaskFrame.hostTurns(session.quarterTurns)
        let size = session.sourceSize
        func view(_ x: Int, _ y: Int) -> CGPoint {
            let p = turn.apply(CGPoint(x: CGFloat(x) / size.width, y: CGFloat(y) / size.height))
            return CGPoint(x: shown.minX + p.x * shown.width, y: shown.minY + p.y * shown.height)
        }
        let a = view(box.x, box.y), b = view(box.x + box.width, box.y + box.height)
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
    }

    private static func rect(_ value: DragGesture.Value) -> CGRect {
        CGRect(origin: value.startLocation, size: value.translation).standardized
    }

    private func pick(_ rect: CGRect, shown: CGRect, area: CGRect, session: RawNegativeSession) {
        let source = session.sourceSize
        guard let box = MaskFrame.sourcePixels(drag: rect, shown: shown, viewport: area,
            toSource: MaskFrame.hostTurns(-session.quarterTurns), width: Int(source.width), height: Int(source.height)) else {
            message = L("Keep the selection inside the photograph.")
            return
        }
        let region = RawNegative.Region(x: Int(box.minX), y: Int(box.minY), width: Int(box.width), height: Int(box.height))
        busy = true
        job?.cancel()
        job = Task {
            defer { busy = false }
            do {
                let next = try await renderer.selecting(region, in: session)
                try Task.checkCancellation()
                self.session = next
                dirty = true
                compare = false
                syncTone()
                message = nil
                redraw()
            } catch RawNegative.SampleError.clipped { message = L("Overexposed film. Select another border.") }
            catch RawNegative.SampleError.uneven { message = L("Uneven film. Avoid the picture and sprocket holes.") }
            catch { message = L("Choose a small strip of clear film and try again.") }
        }
    }

    private func syncTone() {
        if let edit = session?.adjustment { tone = Tone(gamma: edit.gamma, balance: edit.balanceEV) }
    }

    private func change(_ action: (inout RawNegativeSession) -> Void) {
        guard var next = session else { return }
        action(&next)
        session = next
        dirty = true
        zoomPoint = nil
        compare = false
        syncTone()
        message = nil
        redraw()
    }

    private func commitTone() {
        guard var next = session, let edit = next.adjustment,
              tone.gamma != edit.gamma || tone.balance != edit.balanceEV else { return }
        do {
            try next.adjust(gamma: tone.gamma, span: edit.span, balanceEV: tone.balance)
            session = next
            dirty = true
        } catch { syncTone(); message = L("Could not apply negative adjustments.") }
    }

    private func redraw() {
        guard let session else { return }
        job?.cancel()
        job = Task {
            do {
                let result = try await renderer.render(session, original: compare, tone: tone)
                try Task.checkCancellation()
                drawnTurns = session.quarterTurns
                image = result
            } catch is CancellationError {} catch { message = L("Could not apply negative adjustments.") }
        }
    }

    private func save() {
        guard let session else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await RawNegativeDrafts.shared.save(session, beside: input.library, replacing: saved,
                                                        isCurrent: isCurrent)
                dirty = false
                dismiss()
            } catch RawNegativeDrafts.Failure.detached {
                message = L("This photo has moved or left the library. Reopen it before saving.")
            } catch RawNegativeDrafts.Failure.conflict {
                message = L("This draft changed in another window. Reopen it before saving.")
            } catch { message = L("Could not save the negative draft.") }
        }
    }
}
#endif
