//  Review250Snapshots.swift — 2.5.0's sheets that no capture of the window can show, drawn offscreen (the review of
//  2026-11-25). A sheet, a popover and an alert are windows of their own, and the in-app checks' `--capture-window`
//  draws them blank; these pages draw the views themselves, with a library's worth of LUTs and an import's lines laid
//  in (`LUTLibrary.showForSnapshot`), so every word can be read in each language:
//
//      tools/snapshot.sh --only R7-luts,R7-luts-empty,R7-encoding,R7-encoding-one,R7-remove,R6-combinations
//      tools/snapshot.sh --language zh-Hans --only …
//
//  Remove's confirmation is an alert, which no offscreen window can host: `R7-remove` draws its title and its message
//  (the very `LUTManagerList.removeLine`) in a box of an alert's width, to read the words, not the alert.

import SwiftUI

enum Review250Snapshots {
    /// A library of four LUTs, one of them missing, and one with a name longer than a row.
    @MainActor static func seed(empty: Bool = false) {
        #if DEBUG
        guard !empty else { LUTLibrary.shared.showForSnapshot([]); return }
        let assets = [
            LUTAsset(id: "a", name: "Kodak 2383 D65", size: 33, encoding: .srgb),
            LUTAsset(id: "b", name: "Teal shadows", size: 65, encoding: .displayP3),
            LUTAsset(id: "c", name: "Kodak Vision3 5219 to 2383 print emulation, D60 white, from a colourist's pack", size: 33, encoding: .rec709),
            LUTAsset(id: "d", name: "Night blue", size: 17, encoding: .srgb),
        ]
        let outcomes = [
            LUTImportOutcome(file: "Kodak 2383 D65.cube", result: .added(assets[0])),
            LUTImportOutcome(file: "grade_v2_final_FINAL.cube", result: .refused(.incomplete(rows: 35_000, of: 35_937))),
            LUTImportOutcome(file: "camera-to-log.cube", result: .refused(.notThreeD)),
            LUTImportOutcome(file: "2383 copy.cube", result: .refused(.duplicate(name: "Kodak 2383 D65"))),
            LUTImportOutcome(file: "Night blue.cube", result: .restored(assets[3])),
        ]
        LUTLibrary.shared.showForSnapshot(assets, missing: ["d"], outcomes: outcomes)
        #endif
    }

    @MainActor static var pages: [SnapshotPage] {
        [
            SnapshotPage("R7-luts", "2.5.0 · Edit Combinations, its LUTs side") { model in
                // Laid in after the app's own read of the (empty) scratch library has landed, or it empties the list.
                PresetSheet(session: model.session(for: DarkroomSnapshots.upright(model)), side: .luts)
                    .frame(width: 540, height: 720)
                    .task { try? await Task.sleep(for: .milliseconds(150)); seed() }
            },
            SnapshotPage("R7-luts-empty", "2.5.0 · Edit Combinations, no LUTs yet") { model in
                PresetSheet(session: model.session(for: DarkroomSnapshots.upright(model)), side: .luts)
                    .frame(width: 540, height: 420)
                    .task { try? await Task.sleep(for: .milliseconds(150)); seed(empty: true) }
            },
            SnapshotPage("R6-combinations", "2.5.0 · Edit Combinations, its Combinations side") { model in
                PresetSheet(session: model.session(for: DarkroomSnapshots.upright(model)), side: .combinations)
                    .frame(width: 540, height: 520)
            },
            SnapshotPage("R7-encoding", "2.5.0 · These LUTs expect") { _ in
                LUTEncodingAsk(ask: LUTImportAsk(files: [URL(fileURLWithPath: "/a.cube"), URL(fileURLWithPath: "/b.cube")]),
                               go: { _ in }, cancel: {})
            },
            SnapshotPage("R7-encoding-one", "2.5.0 · This LUT expects") { _ in
                LUTEncodingAsk(ask: LUTImportAsk(files: [URL(fileURLWithPath: "/a.cube")]), go: { _ in }, cancel: {})
            },
            SnapshotPage("R7-remove", "2.5.0 · Remove a LUT: the alert's words") { model in
                let a = LUTAsset(id: "a", name: "Kodak 2383 D65", size: 33, encoding: .srgb)
                VStack(alignment: .center, spacing: 8) {
                    Text(L("Remove “\(a.name)”?")).font(.headline).foregroundStyle(Theme.text)
                    Text(LUTManagerList.removeLine(for: a, presets: model.editPresets)).font(.footnote)
                        .foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    // The same words with two presets naming it, as `removeLine` writes them.
                    let names = LUTWords.names(["Portra warm", "Night blue"])
                    Text(LUTWords.sentences([L("Used by \(2) presets: \(names)."),
                                             L("Pictures that use it will be drawn without it and will say so.")]))
                        .font(.footnote).foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16).frame(width: 260).background(Theme.sheet, in: RoundedRectangle(cornerRadius: 12))
            },
        ]
    }
}
