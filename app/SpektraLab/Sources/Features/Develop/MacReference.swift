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
    var unavailable = false

    func remove() { still = nil }

    func pin(_ page: OpenFrameSession) {
        guard let frame = page.frame, page.isHeld, !page.isCatchingUp, !page.controlHeld,
              !page.watermarkOverlayLive, page.alone == nil,
              let base = page.developedCGImage, let picture = page.developed?.picture,
              page.layer2.picture == picture, page.layer2.isActive == page.edit.finishedActs(isComposite: frame.isComposite),
              let image = page.layer2.isActive ? page.layer2.finishedImage : base else {
            unavailable = true
            return
        }
        // Edit crops after the live pass, in the geometry of the whole develop.
        let size = CGSize(width: base.width, height: base.height)
        still = Still(id: frame.id, name: frame.fileName, image: image, look: HDRLook.of(page.edit, page.hdr),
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
                    Text(verbatim: still.name).lineLimit(1).truncationMode(.middle)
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
