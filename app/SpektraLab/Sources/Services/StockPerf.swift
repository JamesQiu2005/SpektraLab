//  StockPerf.swift — what Develop's film and paper browser costs, counted where it is spent (2.5.0, 2026-11-24).
//
//  The owner called the Develop page "almost not usable" once the catalogue went from 29 films to 121 (PR #143); the
//  measurements behind that were wall times taken on another Mac (docs/prd/2026-11-23-2.5.0-bedrock.md §2.2). A wall
//  time on a Mac where two other agents are building measures them, so the browser counts its own work instead, and
//  `Sources/Mac/MacStockPerfCheck.swift` (`tools/stock_perf_check.sh`) reads the counts round each action a person
//  takes: how many card views and grids SwiftUI evaluated, how many card plans were made, how many cards were rendered,
//  read back or served from memory.
//
//  Plain integers on the main actor, in every build (the Release app is measured too: its SwiftUI is not the Debug
//  build's, and the owner's complaint was about both). An increment is the whole cost; nothing here is read unless a
//  check asks.

import Foundation

@MainActor
enum StockPerf {
    struct Tally: Equatable, Sendable {
        /// `StockCardButton.body`: a card's face asked for again (each one reads its state from the strip).
        var cardBodies = 0
        /// `StockGrid.body` / `StockPreviewRow.body`: a strip's grid or row laid out again.
        var gridBodies = 0
        /// `StockPreviewPanel.body`: the column's Film & Paper.
        var panelBodies = 0
        /// `EngineRouter.cardPlan` asked by the strips (`StockPreviews.pump`).
        var plans = 0
        /// Registrations for a card-sized copy of a foreground decode.
        var feeds = 0
        /// Card jobs handed to the scheduler, and how they ended.
        var submitted = 0, rendered = 0, cancelled = 0, failed = 0
        /// Cards served without a render: from the memory cache (a state set from it), and read back from disk.
        var fromMemory = 0, fromDisk = 0
        /// Card states the strips changed (`StockStrip.set`): each is a change some view observes.
        var stateChanges = 0
    }

    static var tally = Tally()

    /// Whether `--stock-perf-check` may run in this launch: only under a scratch home (`CFFIXED_USER_HOME`) **and** with
    /// settings that are not a person's. `CFFIXED_USER_HOME` does not move the app's defaults domain, and
    /// `--defaults-suite` is honoured in Debug alone (`AppServices`), so in the Release build the argument's presence
    /// proved nothing: a shipped app launched with both wrote the run's library and settings into its owner's own
    /// domain. What does prove it: the suite actually in use (`defaultsAreOwn`, Debug), or a check's own copy of the
    /// app, whose bundle id — and so whose standard domain — is the run's (`tools/check_app.sh`).
    nonisolated static func mayMeasure(environment: [String: String], arguments: [String], bundleID: String?,
                                       defaultsAreOwn: Bool) -> Bool {
        guard let home = environment["CFFIXED_USER_HOME"], !home.isEmpty else { return false }
        if defaultsAreOwn, arguments.contains("--defaults-suite") { return true }
        return bundleID?.hasPrefix(checkBundlePrefix) ?? false
    }

    /// `tools/check_app.sh`'s bundle ids: `com.spektralab.mac.check.<tag>`.
    nonisolated static let checkBundlePrefix = "com.spektralab.mac.check."
}
