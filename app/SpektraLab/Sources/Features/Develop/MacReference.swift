// MacReference.swift — one finished picture kept beside the frame being edited.
// The develop host outlives a change of frame. It holds the pixels, never a session,
// a thumbnail key or an edit that could be re-rendered after Undo.

import SwiftUI

@MainActor @Observable
final class MacReference {
    struct Still {
        let id: LibraryFrame.ID
        let name: String
        let image: CGImage
        let look: HDRLook?
        let size: CGSize
        let crop: Geometry
    }

    private(set) var still: Still?
    var refusal: String?

    func remove() { still = nil }

    func pin(_ page: OpenFrameSession) {
        refusal = nil
        guard let frame = page.frame, page.isHeld else { refusal = L("The picture is no longer open."); return }
        guard !page.controlHeld, !page.watermarkOverlayLive, page.alone == nil,
              page.toolPreview.active == nil, !MaskTools.shared.aloneShown(page) else {
            refusal = L("Finish the current adjustment or preview before pinning.")
            return
        }
        guard !page.isCatchingUp, let base = page.developedCGImage, let picture = page.developed?.picture,
              page.layer2.picture == picture, page.layer2.isActive == page.edit.finishedActs(isComposite: frame.isComposite),
              let image = page.layer2.isActive ? page.layer2.finishedImage : base else {
            refusal = L("Wait for the finished picture, then try again.")
            return
        }
        // Edit crops after the live pass, in the geometry of the whole develop.
        let size = CGSize(width: base.width, height: base.height)
        still = Still(id: frame.id, name: frame.fileName, image: image, look: HDRLook.of(frame.filmed(page.edit), page.hdr),
                      size: size, crop: frame.isPair ? .default : page.edit.printCrop.onFinished(size))
    }
}

struct MacReferenceView: View {
    let reference: MacReference
    let still: MacReference.Still
    let current: LibraryFrame.ID
    @Environment(\.scenePhase) private var phase
    @State private var missing = false
    private struct SourceCheck: Equatable {
        let current: LibraryFrame.ID
        let source: URL?
        let phase: ScenePhase
    }
    @Environment(AppSettings.self) private var settings
    @Environment(AppServices.self) private var model

    var body: some View {
        let source = model.library.frame(still.id)
        let check = SourceCheck(current: current, source: source?.developSource, phase: phase)
        ZStack {
            GeometryPicture(geometry: still.crop, imageSize: still.size) { _ in
                HDRImage(image: GamutProof.shared.proofed(still.image, settings.canvasGamut))
                    .environment(\.hdrLook, still.look)
            }
                .padding(DevelopCanvas.fitInset)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("Reference photo"))
                .accessibilityValue(still.name)
                .accessibilityIdentifier("mac.develop.reference.image")
            VStack {
                HStack(spacing: 6) {
                    Image(systemName: "pin.fill").accessibilityHidden(true)
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: still.name).fixedSize()
                        ScrollView(.horizontal) { Text(verbatim: still.name).fixedSize() }
                            .scrollIndicators(.hidden)
                    }.help(still.name)
                    Button(action: reference.remove) {
                        Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .accessibilityLabel(L("Remove Reference"))
                    .accessibilityIdentifier("mac.develop.reference.remove")
                }
                .font(.caption)
                .padding(.leading, 10).padding(.trailing, 3)
                .background(.black.opacity(0.72), in: Capsule())
                .foregroundStyle(.white)
                if missing || source?.original.isAvailable != true {
                    Label(L("Reference original unavailable"), systemImage: "exclamationmark.triangle")
                        .font(.caption).padding(6).background(.black.opacity(0.72), in: Capsule())
                }
                Spacer()
            }.padding(8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        // An external volume can disappear before the catalogue notices. Keep the frozen
        // pixels and label them, without asking the disk on every slider movement.
        .task(id: check) {
            guard let url = check.source else { missing = false; return }
            for await readable in Self.availability(url) {
                guard !Task.isCancelled else { return }
                missing = !readable
            }
        }
    }

    // Watch the parent so moving a file back restores the badge as well. O_EVTONLY
    // does not hold the volume mounted. This stream lives only as long as the pin.
    private nonisolated static func availability(_ url: URL) -> AsyncStream<Bool> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let queue = DispatchQueue(label: "mac.reference.source", qos: .utility)
            queue.async {
                let check: @Sendable () -> Void = {
                    continuation.yield(FileManager.default.isReadableFile(atPath: url.path))
                }
                let fd = open(url.deletingLastPathComponent().path, O_EVTONLY)
                guard fd >= 0 else { check(); continuation.finish(); return }
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: queue)
                source.setEventHandler(handler: check)
                source.setCancelHandler { close(fd) }
                continuation.onTermination = { _ in source.cancel() }
                source.activate()
                check()
            }
        }
    }
}

// No write to the session, its history, its normal pass or the full-size
// renderer. The extra pass exists only while this eye owns the canvas.
@MainActor @Observable
final class MacToolPreview {
    struct Hold {
        let token: UUID
        let frame: UUID
        let tool: AdjustTool
        let pass: Layer2Live
        let edit: FrameEdit
    }
    private(set) var active: Hold?

    @discardableResult
    func begin(_ tool: AdjustTool, page: OpenFrameSession, token: UUID) -> Bool {
        let live = page.layer2
        guard page.isHeld, !page.controlHeld, !page.isCatchingUp,
              !page.watermarkOverlayLive, page.alone == nil, !MaskTools.shared.aloneShown(page),
              let picture = live.picture, page.edit.adjustments.enabled,
              live.adjustments == page.edit.drawnAdjustments, !tool.isNeutral(in: live.adjustments) else { return false }
        end()
        var without = live.adjustments
        tool.reset(&without)
        let pass = Layer2Live()
        pass.show(adjustments: without)
        pass.show(layers: live.layers)
        pass.show(marks: live.marks)
        pass.show(picture: picture)
        active = Hold(token: token, frame: page.frameID, tool: tool, pass: pass, edit: page.edit)
        return true
    }

    // SwiftUI can deliver the last drag's change after the next press.
    // Compare against what this hold actually started with.
    func endIfChanged(_ page: OpenFrameSession) {
        guard let hold = active else { return }
        if hold.edit != page.edit || hold.pass.picture != page.layer2.picture { end(hold.token) }
    }

    func end(_ token: UUID? = nil) {
        guard let held = active, token == nil || token == held.token else { return }
        active = nil
        held.pass.close()
    }
}

struct MacToolEye: View {
    let session: OpenFrameSession
    let tool: AdjustTool
    @Environment(\.scenePhase) private var scene
    @State private var token = UUID()
    @FocusState private var focused: Bool
    private var preview: MacToolPreview { session.toolPreview }
    private var label: String {
        // Optical effects and RAW lens correction require a new negative.
        // The eye here is deliberately named for just the live vignette.
        let name = tool == .lens ? L("Vignette") : tool.title
        return L("Hold to preview without \(name)")
    }

    var body: some View {
        let held = preview.active?.token == token
        Button {
            // Assistive activation has no physical up event.
            if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning { pulse() }
        } label: {
            Image(systemName: held ? "eye.slash" : "eye")
                .font(.system(size: 13)).foregroundStyle(held ? Theme.accent : Theme.dim)
                .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(EyePress { down in
            if down { begin() } else { preview.end(token) }
        })
        .disabled(!session.edit.adjustments.enabled || session.controlHeld || session.isCatchingUp ||
                  MaskTools.shared.aloneShown(session))
        .focusable(true)
        .focused($focused)
        .onChange(of: focused) { _, focus in if !focus { preview.end(token) } }
        .onKeyPress(.return, phases: [.down, .up]) { key in
            if key.phase == .down { begin() } else { preview.end(token) }
            return .handled
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier("adjust.section.preview.\(tool.rawValue)")
        .accessibilityAction(named: L("Preview for two seconds"), pulse)
        .help(label)
        .onChange(of: scene) { _, phase in if phase != .active { preview.end(token) } }
        .onReceive(NotificationCenter.default.publisher(for: UIWindow.didResignKeyNotification)) { _ in preview.end(token) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in preview.end(token) }
        .onDisappear { preview.end(token) }
    }

    private func begin() {
        token = UUID()
        preview.begin(tool, page: session, token: token)
    }

    private func pulse() {
        begin()
        let key = token, pass = preview
        Task {
            try? await Task.sleep(for: .seconds(2))
            pass.end(key)
        }
    }

    private struct EyePress: ButtonStyle {
        let changed: (Bool) -> Void
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onChange(of: configuration.isPressed) { _, pressed in changed(pressed) }
        }
    }
}
