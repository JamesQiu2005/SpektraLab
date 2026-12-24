//  FilmOffNotice.swift — the one line at the top of 胶片与相纸 and 格式 while film simulation is off (DESIGN 2.5.0 §9).
//
//  Apply Film Emulation off (`FrameEdit.filmOff`) routes the frame to Apple's own decode with Edit on top
//  (`EngineHost.digital`): none of the film's colour, blur or grain. What prints on the film — the film edge, the date
//  back, the light leak — stays as it is set and answers as ever (`FilmPlate`; the owner, 2026-12-23). The film's other
//  controls stay where they are, dimmed, their values kept (`rowEnabled(appliesFilm)`), and this line says why, with
//  the way back beside it: **Turn On** is the switch's own act (`setAppliesFilm(true)`, one step of Undo). Not on a
//  double exposure or a half-frame pair, which are always the film's and have no switch (`LibraryFrame.appliesFilm`).

import SwiftUI

struct FilmOffNotice: View {
    let session: OpenFrameSession

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L("Film simulation is off: no film colour, blur or grain. Film Edge, Date Back and Light Leak still print."))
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

    /// Shown where the frame is a photograph with the film off: a double and a pair are always the film's, with no switch.
    static func shows(_ session: OpenFrameSession) -> Bool { !session.appliesFilm }

    #if DEBUG
    /// How many are on screen now (`MacFilmOffCheck`).
    @MainActor static var drawn = 0
    /// Its Turn On pressed through its own action.
    static let press = Notification.Name("spk.drive.filmOff.turnOn")
    #endif
}
