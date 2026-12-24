//  FeatureFlags.swift — what is built and deliberately not offered.
//
//  The desktop's rule (`FeatureFlags.swift` there): a control for settings that
//  cannot be seen or changed is a control that lies, so a feature that is held
//  back is held back whole — its pages, its rows, and every line that
//  advertises it — while its settings stay in the model, so nothing has to be
//  migrated when it comes back.

import Foundation

enum FeatureFlags {
    /// **Whether a screen of this Mac can show HDR at all** (the owner, 2026-11-04: "if it is on
    /// non-HDR machine we simply hide the HDR toggle throughout the app"): what the panels
    /// themselves say they can do (potential EDR headroom over 1.05). On the Mac **any** attached screen's, and read
    /// again whenever a screen changes (`HDRDisplays`, D5), not once at launch. False hides every
    /// HDR control and every page's HDR picture; **not** a file's map (`HDRGainMap.supported`, the system's gate).
    /// True where nothing has asked (the macOS checks).
    nonisolated(unsafe) static var screenShowsHDR = true

    /// **Film Edge** (overscan): the film around the picture — rebate, holes,
    /// edge print (design ids D2-D6, RFC-032). **On** since 2026-10-04, when
    /// the owner lifted the hold of 2026-10-03.
    ///
    /// With it: the Film Edge row on the Frame tab and its four-step flow, the
    /// seventh clipboard group, the Body row in Settings, and a frame shown in its film wherever its
    /// picture is shown. Off, all of those go and `FilmEdgeSettings` stays in
    /// every edit.
    static let filmEdge = true

    /// The **Date Back**: a date exposed onto the negative (RFC-031). On with
    /// Film Edge; it also works alone, in the bare frame.
    static let dateBack = true

    /// The **half-frame pair**: two half frames on one strip of 135
    /// (`overscan_pair`). In the engine, and held back on the host from
    /// 2026-10-04 ("we haven't decided its appearance yet") until the owner
    /// decided it on 2026-10-09: the desktop's way of pairing and its design,
    /// brought to the host (`Model/HalfFramePair.swift`, `Features/Pair`,
    /// `design/pair`). **On since the night of 2026-10-09**: a pair is a
    /// library item the engine develops and exports (`Engine/PairDevelop.swift`,
    /// `tools/pair_check.sh`), reached from Select's *Pair*, from a half
    /// frame's Film Edge and from its own develop page. The owner has not
    /// seen its pages yet: turning this off takes the three ways in away and
    /// leaves every frame as it was (a pair already made stays an item of the
    /// library, and still develops).
    static let halfFramePair = true

    /// **Finishing in the background**: an export that keeps developing after
    /// the app leaves the screen, with its progress shown outside the app
    /// (design/flow: the notes on E1 and E2, and the switch in Settings).
    ///
    /// Off because it is not built. the operating system refuses GPU work to an app that is not
    /// in front — the bench was refused the same way — so the scheduler holds
    /// every job until the app is back (RFC-036 §6.7); carrying on needs a
    /// continued-processing task around a real engine. While it is off the two
    /// export notes say to keep the app open, which is true, and the Settings
    /// switch is shown off and cannot be turned on. The drawings' own words
    /// come back with the flag.
    static let backgroundFinish = false

    /// **像差 Character**, 编辑 › 镜头's named lenses (PRD-D §3.4, §6 q3: the owner, 2026-11-11 — ships later). The
    /// model, the tables (`LensPreset`) and the wire are built; the page and the clipboard leave it out, and the
    /// wire sends none of it, until this is on (and the engine has its fields, `EngineFeatures`).
    static let lensCharacter = false

    /// **蒙版图层 in the panel and on its page** (PRD-E M1, design/masks/MASKS-SPEC.md §12): a single photograph's 图层
    /// panel unfolds with its mask layers, the selection and tool rows, 不透明度 and a layer's own page. On in every build
    /// since M1c (2026-11-13), when the last of the seams M1a left (主体 · 背景 · 人, 组合蒙版, 完善蒙版…) was filled and
    /// `MaskSeams` deleted. Off, the panel is as it was before M1; the layers an edit holds still apply wherever the frame
    /// is shown.
    static let maskLayers = true

    /// **LUTs** (DESIGN 2.5.0 §7): Edit's LUT tool, its manager in Edit Combinations, its Copy Settings group, the
    /// fourth group and mark of Edit's Presets, the Export page's missing-LUT line, Settings › Storage's row.
    ///
    /// **Off in 2.5.0** (the owner, 2026-12-23: "准备打包的 2.5.0 版本会包含 LUT 相关代码，但是界面上不暴露"; DESIGN 2.5.0
    /// §18): the code is built, compiled and tested, and nothing of it can be reached. This is the one switch: every
    /// LUT control, row, page, message and wording asks it. An edit that carries a LUT draws it wherever the frame is
    /// shown, whatever this says, and nothing kept is rewritten; nothing new puts a LUT on a picture while it is off.
    ///
    /// A `var` the app never sets. A check that holds the hidden pages turns it on for its own run: a Debug build's
    /// launch with `--lut-interface`, which `--lut-check` implies (`AppServices.launch`, `tools/lut_check.sh`), and
    /// the self-tests that hold the LUT's group set it themselves. A release build has no way to.
    nonisolated(unsafe) static var luts = false
}
