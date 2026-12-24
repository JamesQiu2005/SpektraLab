//  Follows.swift — an action for a value, which always hears the last one (2.5.0 DESIGN §14).
//
//  **SwiftUI drops one.** A value that changes twice while one display frame is made has its `.onChange(of:)` and its
//  `.task(id:)` left out the second time (the log: "onChange(of: UUID) action tried to update multiple times per frame"), and
//  nothing asks again until it next changes. The view's body *is* made with the last value; its action never hears it. Seen
//  2026-12-23: two steps along the strip a few milliseconds apart left the page on the first one's frame with the strip on
//  the second (5 runs in 24 of `hdr_choice_check`), and ten quick taps in Edit left the canvas on an older picture's HDR
//  rendition under Edit's current one (4-11 runs in 150), each until something else moved.
//
//  So where a lost action would leave another picture, page or size on the screen, the value is taken as the body is made and
//  acted on in the main actor's next turn: every value between may be passed over, the last one never. `.onChange` stays
//  where the act belongs to the same update, with this beside it where the act may be done twice.
//
//  **A turn later is later.** An act that writes one model from another reads both as they stand when it runs, not the value
//  it was handed: the library's edit taken by the page as it was handed put an older edit over a newer (`hdr_choice_check`
//  red on every run).

import SwiftUI

extension View {
    /// `act` with the last `value` whenever it has changed, in the next turn; with `initial`, for the first one too.
    func follows<V: Equatable>(_ value: V, initial: Bool = false, _ act: @escaping @MainActor (V) -> Void) -> some View {
        modifier(Follows(value: value, initial: initial, act: .now(act)))
    }

    /// `.task(id:)` that misses no last value: `act` for the first and for each change, the one before cancelled, all of it as
    /// the view goes.
    func followsTask<V: Equatable>(_ value: V, _ act: @escaping @MainActor () async -> Void) -> some View {
        modifier(Follows(value: value, initial: true, act: .task(act)))
    }
}

#if DEBUG
/// `--edit-refresh-check-break dropped`: SwiftUI's own two in its place.
enum FollowsRules { nonisolated(unsafe) static var dropped = false }
#endif

private struct Follows<V: Equatable>: ViewModifier {
    enum Act {
        /// Run in the turn that finds the view still here: begun in a task of its own it ran a turn after the page had
        /// gone, and took up a session nobody let go of (2026-12-23).
        case now(@MainActor (V) -> Void)
        case task(@MainActor () async -> Void)
        var cancels: Bool { if case .task = self { true } else { false } }
    }
    let value: V
    let initial: Bool
    let act: Act
    @State private var box = Box()

    @MainActor final class Box {
        /// The newest value seen, with what to do about it; and whether it changed since it was last acted on. Not "differs from
        /// the last acted on": a value gone and back inside one frame has had its `onChange` run for the one between.
        private var latest: (value: V, act: Act)?
        private var changed = false
        private var here = false, asked = false, begun = false
        private var running: Task<Void, Never>?

        func see(_ value: V, _ act: Act) {
            if let was = latest?.value, was != value { changed = true }
            latest = (value, act)
            if here, changed { ask() }
        }
        func appear(initial: Bool, cancels: Bool) {
            here = true
            // A task runs again as its view comes back; an act only for a value it has not heard.
            if cancels || (initial && !begun) { changed = true }
            begun = true
            if changed { ask() }
        }
        func disappear() {
            here = false
            running?.cancel(); running = nil
        }
        private func ask() {
            guard !asked else { return }
            asked = true
            Task { @MainActor in
                asked = false
                guard here, changed, let latest else { return }
                changed = false
                switch latest.act {
                case .now(let act): act(latest.value)
                case .task(let act):
                    running?.cancel()
                    running = Task { @MainActor in await act() }
                }
            }
        }
    }

    func body(content: Content) -> some View {
        #if DEBUG
        if FollowsRules.dropped {
            switch act {
            case .now(let act): content.onChange(of: value, initial: initial) { _, now in act(now) }
            case .task(let act): content.task(id: value) { await act() }
            }
        } else { followed(content) }
        #else
        followed(content)
        #endif
    }

    private func followed(_ content: Content) -> some View {
        let _ = box.see(value, act)
        return content
            .onAppear { box.appear(initial: initial, cancels: act.cancels) }
            .onDisappear { box.disappear() }
    }
}
