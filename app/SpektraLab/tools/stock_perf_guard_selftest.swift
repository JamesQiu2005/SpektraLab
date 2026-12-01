//  stock_perf_guard_selftest.swift — when the film and paper browser's measurement (`--stock-perf-check`, compiled into
//  the Release build too) may run: `StockPerf.mayMeasure`, checked on this Mac (2.5.0 hardening, 2026-11-25).
//
//      tools/gate.py selftest --only stock_perf_guard_selftest
//      <binary> --self-test     # the rule as it stood before must be caught
//
//  The check opens a library, makes frames and writes settings, so it promises never to run on a person's library or
//  settings. Its guard used to ask only that `CFFIXED_USER_HOME` was set and that `--defaults-suite` was *named* — but
//  the app honours `--defaults-suite` in Debug alone (`AppServices`), and `CFFIXED_USER_HOME` does not move the defaults
//  domain, so a shipped (Release) app launched with both ran the check in its owner's own settings. Held here: a
//  Release launch of the person's own app is refused whatever its arguments say; a check's copy of the app
//  (`tools/check_app.sh`: its own bundle id, so its own domain) and a Debug launch whose suite is really in use run.

import Foundation

typealias Guard = (_ environment: [String: String], _ arguments: [String], _ bundleID: String?, _ defaultsAreOwn: Bool) -> Bool

@MainActor
func check(_ rule: Guard, quiet: Bool) -> Int {
    var failed = 0
    func expect(_ ok: Bool, _ what: String) {
        if !ok { failed += 1; if !quiet { print("  FAILED: \(what)") } }
    }
    let home = ["CFFIXED_USER_HOME": "/Users/x/scratch"]
    let args = ["SpektraLab", "--library", "real", "--defaults-suite", "spk.stock-perf.x", "--stock-perf-check", "/Users/x/run"]
    // The person's own app, from Xcode's local signing or a team's.
    for shipped in ["com.spektralab.mac.local", "com.spektralab.mac.ab12cd34ef", "com.spektralab.mac"] {
        expect(!rule(home, args, shipped, false),
               "a Release launch of \(shipped) (the suite not honoured: its own defaults) is refused, though it names a suite")
        expect(!rule(home, args.filter { $0 != "--defaults-suite" && $0 != "spk.stock-perf.x" }, shipped, false),
               "\(shipped) with no suite at all is refused")
    }
    expect(!rule([:], args, "com.spektralab.mac.check.1234", false), "no scratch home: refused, even on a check's copy")
    expect(!rule(["CFFIXED_USER_HOME": ""], args, "com.spektralab.mac.check.1234", false), "an empty scratch home: refused")
    expect(!rule([:], args, "com.spektralab.mac.local", true), "no scratch home: refused, even with the suite in use")
    // What tools/stock_perf_check.sh launches: a copy with a bundle id of the run's own, Debug or Release.
    expect(rule(home, args, "com.spektralab.mac.check.5f3a9c", false), "a check's copy under a scratch home runs (Release: no suite)")
    expect(rule(home, args, "com.spektralab.mac.check.5f3a9c", true), "a check's copy under a scratch home runs (Debug: the suite)")
    // A Debug build run by hand with its suite really in use.
    expect(rule(home, args, "com.spektralab.mac.local", true), "a Debug launch whose suite is in use runs")
    // A defaults object that is not the standard one, but no suite named: not a check's launch.
    expect(!rule(home, args.filter { $0 != "--defaults-suite" && $0 != "spk.stock-perf.x" }, "com.spektralab.mac.local", true),
           "settings not the standard domain without --defaults-suite: refused")
    return failed
}

@main
@MainActor
enum StockPerfGuardSelftest {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            // The rule before 2026-11-25: the scratch home set and the suite named.
            let before: Guard = { env, args, _, _ in env["CFFIXED_USER_HOME"] != nil && args.contains("--defaults-suite") }
            let failed = check(before, quiet: true)
            print("stock-perf guard self-test: the rule as it stood \(failed > 0 ? "caught (\(failed) failed)" : "NOT CAUGHT")")
            exit(failed > 0 ? 0 : 1)
        }
        let failed = check({ StockPerf.mayMeasure(environment: $0, arguments: $1, bundleID: $2, defaultsAreOwn: $3) }, quiet: false)
        print("stock-perf guard: \(failed == 0 ? "PASS" : "FAIL (\(failed))")")
        exit(failed == 0 ? 0 : 1)
    }
}
