//  FilmOffNotice.swift — the one line at the top of 胶片与相纸 and 格式 while film simulation is off (DESIGN 2.5.0 §9).
//
//  Apply Film Emulation off (`FrameEdit.filmOff`) routes the frame to Apple's own decode with Edit on top
//  (`EngineHost.digital`): no film, no paper, no engine. The two tabs keep every control where it is, dimmed and not
//  answering, their values kept (`rowEnabled(appliesFilm)`), and this line says why, with the way back beside it:
//  **Turn On** is the switch's own act (`setAppliesFilm(true)`: one step of Undo, the film edge and the date back as
//  they were). Not on a half-frame pair, which has no switch. Nothing new is rendered.

import SwiftUI

struct FilmOffNotice: View {
    let session: OpenFrameSession

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L("Film simulation is off. These need a film: they come back as you left them."))
                .font(Theme.Font.note).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            TextButton(title: L("Turn On"), color: Theme.accent, font: Theme.Font.ui(12, .semibold)) { turnOn() }
                .fixedSize()
                .accessibilityIdentifier("develop.film-off.turn-on")
        }
        .padding(.horizontal, 16).padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("develop.film-off")
        #if DEBUG
        .onAppear { FilmOffNotice.drawn += 1 }
        .onDisappear { FilmOffNotice.drawn -= 1 }
        .onReceive(NotificationCenter.default.publisher(for: FilmOffNotice.press)) { _ in turnOn() }
        #endif
    }

    /// The switch's own act, as Apply Film Emulation's toggle makes it.
    private func turnOn() { session.change { $0.setAppliesFilm(true) } }

    /// Shown where the frame is a photograph (or a double) with the film off: a pair has no switch.
    static func shows(_ session: OpenFrameSession) -> Bool { !session.edit.appliesFilm && session.pair == nil }

    #if DEBUG
    /// How many are on screen now (`MacFilmOffCheck`).
    @MainActor static var drawn = 0
    /// Its Turn On pressed through its own action.
    static let press = Notification.Name("spk.drive.filmOff.turnOn")
    #endif
}
