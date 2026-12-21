//  MacPairDrop.swift — a picture dragged from the library's browser onto a half-frame pair's empty half
//  (design/2.5.0/DESIGN.md §4): the drag's start in the grid, and the targets — the canvas's empty half and the 图层
//  panel's empty slot, with its page.
//
//  What is here is the pointer's part, and only that: which half the drag is over, the white frame or the reason
//  while it is, and handing the payload on. Everything after "this payload arrived over this half" is
//  `MacPairFill.drop`, which a check calls with a payload of its own (posted pointer events do not reach a window
//  that is not key, so no check here drives a real drag: the hit targets, the highlight following the pointer and a
//  cancelled drag are a hand's to confirm).
//
//  **The window's import drop is untouched.** It is a `UIDropInteraction` on the window's root view that declines any
//  drag begun in this app (`MacDropOffer.verdict` → `.inApp`), so this drag is never an import, and a Finder drag
//  never fills a pair: these targets ask only for the app's own type.

import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum MacPictureDragging {
    static let type = UTType(exportedAs: MacPictureDrag.typeIdentifier)

    /// The drag just begun, as its item carries it: what a target reads while the drag hovers (the item's data comes
    /// only with the drop). A target asks only while a drag of this type is over it, which is always the latest one.
    static var current: MacPictureDrag?

    /// What dragging `image` carries: it alone, or every chosen cell when it is one of several chosen (Finder's way),
    /// which a pair's half then refuses as more than one.
    static func payload(_ image: MacImage, rows: [MacImage], selection: Set<MacImage.ID>, library: FrameCatalog) -> MacPictureDrag {
        let chosen = selection.contains(image.id) && selection.count > 1 ? rows.filter { selection.contains($0.id) } : [image]
        return MacPictureDrag(source: image.id.source, pictures: chosen.map { cell in
            let composite = cell.kind == .pair || ["spektradouble", "spektrapair", "spektratrichrome"].contains(cell.url.pathExtension.lowercased())
                || cell.develop.flatMap { library.frame($0.frameID) }?.isComposite == true
            return .init(image: cell.id.image, variant: cell.id.variant, fileName: cell.fileName, composite: composite, offline: cell.isOffline)
        })
    }

    /// The item a drag out of the grid carries: the payload, for this process only.
    static func provider(_ drag: MacPictureDrag) -> NSItemProvider {
        current = drag
        let data = drag.encoded()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: MacPictureDrag.typeIdentifier, visibility: .ownProcess) { done in
            done(data, nil)
            return nil
        }
        provider.suggestedName = drag.pictures.first?.fileName
        return provider
    }

    /// The payload a drop brought, read from its item (the drag that began it, if the item cannot be read).
    static func read(_ providers: [NSItemProvider]) async -> MacPictureDrag? {
        guard let p = providers.first(where: { $0.hasItemConformingToTypeIdentifier(MacPictureDrag.typeIdentifier) }) else { return current }
        let data: Data? = await withCheckedContinuation { c in
            _ = p.loadDataRepresentation(forTypeIdentifier: MacPictureDrag.typeIdentifier) { data, _ in c.resume(returning: data) }
        }
        return data.flatMap(MacPictureDrag.decode) ?? current
    }
}

/// A drag over a pair's half: which half, and why it is not taken (nil: it is).
struct MacPairDropHover: Equatable {
    var side: HalfFramePair.Side
    var refusal: MacPairDropRefusal?
}

/// The drop target: asks `MacPairFill` what the half under the pointer would do, and drops through it.
@MainActor
struct MacPairDropDelegate: DropDelegate {
    let pairID: LibraryFrame.ID
    let model: AppServices
    /// The view is a pair's half at all now (the canvas is any frame's): false declines the drag outright.
    var enabled = true
    /// The half under a point of the view (nil: the film, or off the picture).
    let side: (CGPoint) -> HalfFramePair.Side?
    @Binding var hover: MacPairDropHover?

    func validateDrop(info: DropInfo) -> Bool { enabled && info.hasItemsConforming(to: [MacPictureDragging.type]) }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: hover.map { $0.refusal == nil } == true ? .copy : .forbidden)
    }

    func dropExited(info: DropInfo) { hover = nil }

    func performDrop(info: DropInfo) -> Bool {
        update(info)
        let was = hover
        hover = nil
        guard let was, was.refusal == nil else { return false }
        let providers = info.itemProviders(for: [MacPictureDragging.type])
        let pairID = pairID, model = model
        Task { @MainActor in
            let drag = await MacPictureDragging.read(providers)
            await MacPairFill.drop(drag, on: pairID, was.side, model: model)
        }
        return true
    }

    private func update(_ info: DropInfo) {
        guard enabled, let s = side(info.location) else { if hover != nil { hover = nil }; return }
        let next = MacPairDropHover(side: s, refusal: MacPairFill.hover(MacPictureDragging.current, on: pairID, s, model: model))
        if next != hover { hover = next }
    }
}

/// What a half draws while a drag is over it: the white frame and its slot's words when the drag can fill it, the
/// reason in the secondary text when it cannot; nothing over a filled half.
struct MacPairDropMark: View {
    let hover: MacPairDropHover
    let turned: Bool
    var size: CGFloat = 13

    var body: some View {
        ZStack {
            if hover.refusal == nil {
                Rectangle().stroke(Theme.selectionFrame, lineWidth: 2)
                Text(MacPairDropRule.takesWords(left: hover.side == .left, turned: turned))
                    .font(Theme.Font.ui(size, .semibold)).foregroundStyle(Theme.text)
            } else if let words = hover.refusal?.hoverWords {
                Text(words).font(Theme.Font.ui(size, .medium)).foregroundStyle(Theme.secondaryText)
            }
        }
        .multilineTextAlignment(.center)
        // Wrapped, never made smaller or cut to "…" (PAGES.md: shrink the gaps, never the type). Until 2026-11-25 it was
        // two lines at most and scaled down to 0.7 to fit them.
        .padding(4)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// The whole view is one half's drop target (the 图层 panel's empty slot, and its page).
    func macPairSlotDrop(pairID: LibraryFrame.ID, side: HalfFramePair.Side, turned: Bool, model: AppServices) -> some View {
        modifier(MacPairSlotDrop(pairID: pairID, side: side, turned: turned, model: model))
    }
}

private struct MacPairSlotDrop: ViewModifier {
    let pairID: LibraryFrame.ID
    let side: HalfFramePair.Side
    let turned: Bool
    let model: AppServices
    @State private var hover: MacPairDropHover?

    func body(content: Content) -> some View {
        content
            .onDrop(of: [MacPictureDragging.type],
                    delegate: MacPairDropDelegate(pairID: pairID, model: model, side: { _ in side }, hover: $hover))
            .overlay { if let hover { MacPairDropMark(hover: hover, turned: turned, size: 11.5) } }
    }
}
