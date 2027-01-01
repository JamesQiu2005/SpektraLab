# AGENTS.md — SpektraLab for Mac

This is the working guide for the **2.5.2** source tree. Check the current branch, tags,
generator and binaries before reusing any version, timing or test count here.

**Mac distribution requires a Developer ID Application signature, hardened runtime,
Apple notarization, a stapled universal DMG and Gatekeeper acceptance.** A successful
Release build can still be ad-hoc signed. Never publish it directly.

## Start here

- Confirm the requested platform and baseline. Inspect `git status -sb`, `git worktree list`,
  the local and remote heads and any existing session. Preserve local-only commits, unrelated
  changes and other sessions' work. When the owner specifies local main, record its SHA before
  integration. Do not silently pull a different baseline.
- Work on a dedicated branch in a dedicated worktree. From the repository root, for example,
  `git worktree add -b <area>/<topic>-<date> .claude/worktrees/<topic> <base>`.
  Commit there with focused evidence. The owner reviews and approves integration into main.
  Merging locally, pushing commits and distributing binaries have separate scope.
  Honor explicit approval already given for the task. Never infer release approval from a build request.
- Announce edits to `AGENTS.md`, `ARCHITECTURE.md`, `API-SPEC-*` or `CONTRACT-*` before editing.
  Keep private records, originals, credentials, raw logs and scheduler reports out of public changes.
  Clean up only your own merged worktree and branch with `git worktree remove` and `git branch -d`.
  Retain unmerged work unless the owner drops it. Save required evidence outside disposable build folders.
- For a PR, inspect its current head, changes and actual behavior on the chosen base. Preserve
  authorship and credit. Close a superseded PR only when its scope is covered and closure is authorized.
  Leave partial work and unapproved product decisions open.

## Product and code map

The Mac app is [app/SpektraLab](app/SpektraLab), SwiftUI and UIKit on Mac Catalyst.
AppKit-only operations use Objective-C runtime bridges. The C++20/Metal engine is linked
through a C ABI. The app ships two separate helper executables. Python is used for tooling
and reference comparisons. There is no CPU fallback for the Metal render pipeline.

Read [ARCHITECTURE.md](ARCHITECTURE.md) §§0, 5 (Mac 2.x), 7 and 8, plus
[build and test notes](docs/agents/BUILD-AND-TEST.md) and [traps](docs/agents/TRAPS.md).
The 1.x appendix, old SwiftUI/AppKit test targets, `modern_UI/Spektrafilm` commands and
historical packaging instructions are archival. [modern_UI](modern_UI/README.md) still
supplies shared assets. Respect the separate desktop and Windows build paths.

Paths below are relative to `app/SpektraLab/` unless specified.

| Area | Start with | Invariants to verify |
| --- | --- | --- |
| Navigation and gestures | `PAGES.md`, `Sources/Mac/MacWindow.swift`, `MacShortcuts.swift`, `MacScrollZoom.swift` | Respect Apple HIG, keyboard focus, accessibility, gesture ownership and native scrolling. Single-picture Library mode owns pinch zoom and hand panning. A Film/Paper trackpad sequence must survive selection and momentum. |
| Develop, Edit and export | `ENGINE-WIRING.md`, `Sources/Services/OpenFrameSession.swift`, `Sources/Engine/`, `Sources/Services/ExportService.swift` | Compare preview, full detail, canvas and exported files. Exercise held previews, LUTs, masks, proofing and multiple outputs where affected. A transient preview must not change the saved edit. |
| RAW and portraits | `Sources/Engine/FrameDecoder.swift`, `LibRawDecode.swift`, `FaceSelection.swift` | Original, Compare, Crop and Film Edge use decoded RAW when available. Test embedded-preview fallback, orientation, dimensions and cache reuse. Inspect face and body boundaries and brush refinement. |
| Library and import | `MAC-LIBRARY-DATA.md`, `Sources/Mac/Library/`, `Sources/Mac/LibraryUI/` | Preserve original files, source identity, revisions and per-variant state. Test stale selection, disappeared sources, refusals and relaunch. A linked Capture One catalog stays read-only. Test independent copies separately. |
| Pair, layers and film edges | `PAIR-WIRING.md`, `Sources/Features/Pair/`, `Sources/Mac/Layers/`, [film edges](docs/FILM-EDGE-2.5.1.md) | Check seam placement, undo, masks, layer order, the chosen source at export and lettering coverage. |
| Localization and updates | `LOCALIZATION.md`, `Sources/Services/UpdateCheck.swift` | Check actual localized layouts. The app compares version then numeric build and opens the download link. |

Follow surrounding conventions. Keep observable UI state on the main actor, isolate shared
mutable work, and preserve cancellation and stale-result checks. Keep C ABI calls `noexcept`.
Use an isolated defaults suite and scratch library, copy fixtures before developing, and keep
edits in the library's variant data. Never test against a user's working catalog or persist
settings in their standard defaults.

## Engine and data contracts

> 不要为了修 rendering problem 去污染 material model。

Treat the film and paper profiles as measured capabilities. Scene placement precedes
film, output headroom follows print, and the final look belongs in Layer 2. Fix the stage
that owns the error. Preserve the 81 × 5 nm sampling, profile data and log-exposure axis.

- Update [the render contract](API-SPEC-callable-render-service.md) with any wire change
  in the same commit. Follow [the frontend contract](CONTRACT-frontend-backend.md) §1.
  Check Swift serialization, C++ decoding, all consumers and `engine/tests/parity_schema.py`.
  A new field needs the same nesting, defaults and units across them.
- Preserve the safe Metal flags `-fmetal-math-mode=safe` and `-fmetal-math-fp32-functions=precise`
  and the `spk_metal_math_probe` check. Keep kernels outside the Xcode target. Retain
  `SPK_NODE` and blur component flushes required for buffer reuse. Read trap 21 before
  touching `kMidgrayProbeColourSpace`.
- Keep the render parity limit at 1/2550 (about 3.9e-4, §8.6). Any change needs owner
  agreement and measurements. Preserve stricter case-specific checks. Compare wide-region
  reprints at 1:1 against the whole frame. Keep float precision and let over-budget
  exposures miss the cache. A packed exposure previously changed a sample by 4848/65535.
- Use the external spektrafilm reference for parity and rebaking. Tracked resources ship
  in the app. Do not restore `tests/baseline/`. Keep historical instrumentation and
  expected failures intact where still present, including the old histogram marker until
  the underlying issue is fixed.
- Respect GPL-3.0-or-later and the separate CC BY-SA 4.0 attribution for spektrafilm
  profiles and derivatives. See [notices](license/NOTICE.md). Keep third-party licenses,
  source pins and model attribution with their artifacts. Avoid incompatible dependencies.

## Build and coordination

Use Xcode 27 or later with the Metal toolchain and Python 3. The Mac floor is macOS 14
(Catalyst 17.0). Keep the generator, macabi objects and Metal deployment targets aligned.
[The build workflow](.github/workflows/build.yml) checks a clean Debug build.
A local gate still needs the proper Mac, fixtures and oracle even when CI is unavailable.

Coordinate through [one shared session](app/SpektraLab/tools/gate/SWARM.md) across
worktrees and SDK work. Reuse `SPK_SWARM_SESSION` when assigned. For a new session set
`DELIVERY` to the agreed local ISO date and time. Run from the worktree root in Bash.

```bash
set -euo pipefail
RUNNER="$PWD/app/SpektraLab/tools/gate/swarm.py"
if [[ -z "${SPK_SWARM_SESSION:-}" ]]
then
  SPK_SWARM_SESSION=$(python3 "$RUNNER" start --mode interactive --slots 2 \
    --deliver-by "${DELIVERY:?set YYYY-MM-DDTHH:MM}") || exit 1
fi
export SPK_SWARM_SESSION
printf 'Session file: %s\n' "$SPK_SWARM_SESSION"
python3 "$RUNNER" status
cd app/SpektraLab
```

### Run tests under the shared lock

The session file coordinates a group. The lock serializes managed commands for
the same macOS user across sessions, repositories and worktrees. The lock lives
at `/private/tmp/spektralab-swarm-<uid>/.spektralab-tests.lock`. Another terminal
should export the same absolute `SPK_SWARM_SESSION` path and set `RUNNER` from
its own checkout. Never copy the session file or delete the lock to skip a wait.

In a second terminal, start at the other worktree root. Use the path printed by
the coordinator and keep that session file available until all participants finish.

```bash
RUNNER="$PWD/app/SpektraLab/tools/gate/swarm.py"
read -r SPK_SWARM_SESSION
export SPK_SWARM_SESSION
python3 "$RUNNER" status
cd app/SpektraLab
```

From `app/SpektraLab`, with the variables above, run a small check first.
An ordinary `gate.py` invocation automatically queues when the session is set.
A plan only prints scope. Here the first command previews and the second runs
the scheduler's own tests without building the application.

```bash
python3 tools/gate.py selftest --only swarm_selftest --plan
python3 tools/gate.py selftest --only swarm_selftest --jobs 1
```

Give a long job an explicit time estimate. Wrap direct shell checks, Xcode and
external SDK commands once. Nested gate steps inherit the lock. Do not nest
`swarm.py run`, set `SPK_SWARM_HELD` yourself or background work inside a slot.

```bash
python3 "$RUNNER" run --minutes 15 -- nice -n 14 \
  python3 tools/gate.py selftest --only stock_previews_selftest --jobs 1
```

Use `python3 "$RUNNER" dashboard --port 0` in another terminal to see the holder
and queue. `--minutes` is an admission estimate. A queued command can be deferred
if time runs short or resource pressure rises. For exit 3, inspect status, cutoff,
fixture availability and the reported reason before retrying. The lock does not
coordinate unmanaged commands or deduplicate equivalent checks.

### Build a Debug app

Use an active session, before freezing. From `app/SpektraLab` run the following.

```bash
python3 "$RUNNER" run --minutes 30 -- nice -n 14 env SPK_BUILD_JOBS=1 bash tools/build_engine_mac.sh
python3 gen_project.py
python3 "$RUNNER" run --minutes 65 -- nice -n 14 xcodebuild -jobs 1 \
  -project SpektraLab.xcodeproj -scheme SpektraLab -configuration Debug \
  -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath build/DerivedData \
  OTHER_SWIFT_FLAGS='$(inherited) -j1 -num-threads 1' build
```

- Stop on command failure. Regenerate after Swift files change membership or build inputs
  change. Rebuild the Catalyst engine after C++, Metal or resource changes. Check
  `build/engine-macosx/libspektralab_engine.a`, `EngineResources/` and the final bundle.
  A stale bundle can load old data. Generating without the engine can produce an unwired app.
  Standalone `engine/build.sh all` from the root builds the parity dylib and drivers.
- For low impact, use one compile and one test at a time, monitor pressure, swap and heat,
  and serialize GPU and UI work. Check effective compiler settings and child processes.
  Only schedule jobs safe to interrupt. Exclude migrations and library writes.
  Keep each worktree's DerivedData, fixtures and binaries separate.
- Workers use assigned `SPK_SWARM_TASK` values. One integrator owns the combined revision,
  shared checks and reports. Reserve enough time before cutoff, record deferred work,
  and use `freeze`, `handoff` and `report`. Do not publish the raw session or HTML replay.

## Test gates

### Choosing checks

Run from `app/SpektraLab`. Read [gate.py](app/SpektraLab/tools/gate.py),
[selftests.json](app/SpektraLab/tools/selftests.json) and
[the component table](app/SpektraLab/tools/gate_components.json) for the current selection.

| Scope | Evidence |
| --- | --- |
| Local work and owner-approved local merges | Reproduce a regression before the fix, then pass it on the integrated revision. Batch related IDs with `python3 tools/gate.py selftest --only id1,id2`. Rebuild affected targets. Documentation alone needs diff, reference and command checks. |
| Wider coverage | Preview `python3 tools/gate.py change --plan --changed <base>`. Shared or unowned paths can select the entire suite. A plan only describes scope. If it exceeds the agreed work, run relevant checks directly and record the gap. |
| Gate or table edits | Register new checks, run `python3 tools/gate.py self-test` and exercise the changed behavior. |
| Promotion to upstream main | One integrated `gate.py full` with owner authorization. In a shared session `swarm.py final` runs full. Keep this out of routine local commits. |
| Release of the same revision | One `gate.py release` covers full and the broken-rule checks. It replaces a second full run. Run timing separately on a quiet machine. |
| Timing | `python3 tools/gate.py timing --jobs 1`. Respect the configured load threshold (3.5 in 2.5.1). Report ungraded results separately. Use interleaved comparisons and `footprint -p <pid>` for Metal memory. Record actual measurements with claims. |

Reserve full integration for the designated integrator. `python3 "$RUNNER" final`
freezes the session and runs the integrated Debug full suite. It requires an already
built app and sufficient time before delivery. For a release, coordinate a separate
`gate.py release` run outside the development session instead of running both.
For authorized distribution, maintainers follow `docs/agents/MAC-RELEASE.md`
when present. All build and test instructions here work independently.

- Build Debug for in-app checks and Release for shipment. Use the same source, version
  inputs and engine. Debug coverage does not exercise Release-only flags. Verify the
  executable, inputs, fixtures and reports before reusing results or diagnosing failures.
- Default RAWs live in [curated_RAW_test](curated_RAW_test/README.md).
  `SPEKTRALAB_RAW_TESTS` replaces the folder. Preserve the named fixtures and copy any
  extra files to scratch. Set `SPEKTRALAB_REFERENCE_ROOT` to the external spektrafilm
  checkout with `.venv/bin/python` and `src/`. See `tools/gate/engine_check.sh` for NumPy
  and the six parity harnesses. A chart alone cannot establish parity.
- Exit 3 or a required input missing means incomplete. Inspect elapsed time, actual
  fixture counts, skips, hand checks, failing assertions and the final verdict. In
  broken-rule runs, check that every deliberately introduced fault was caught.
  The 2.5.1 rerun took 9454 seconds with one job, 85 self-test steps, 24 normal checks
  and 24 broken-rule groups. These are historical observations, never hardcoded targets.
- Match additional checks to risk. Use `tools/stock_grid_check.sh RAW` for trackpad
  sequences, `tools/perf_check.sh --parts parts` for detail crops, and
  `tools/lens_check.sh --adobe` for an installed Adobe tree. For RAW originals compare
  against an independent decode and check missing-file fallback. Distinguish in-window
  keyboard delivery from cross-process pointer tests. Record undelivered drags as manual.
- Inspect the running app for visible changes. Compare the actual drawable with export
  and any secondary surface. Offscreen snapshots miss a `CAMetalLayer`. Confirm which
  frame and revision each queued export reads while selection or edits change. The old
  `SurfaceAgreementTests` and `batchExporting` names describe the 1.x implementation.
- Exercise Delete and Empty Trash only with test photos on a disposable mounted volume.
  Verify the bytes in macOS Trash, the retained records on refusal, and the state after
  reopening. Check that copying a linked Capture One catalog or session leaves both
  its database and its original photos untouched.
- Consult `screenshots/` before changing the canvas or rails. Keep captures current and
  note UI changes in the commit. Obtain permission to replace owner captures such as
  `screenshots/Screenshot_v2.png`. Never resample 1:1 grain or force-quit an open app.

### Finish a session

Only the coordinator closes the session. After all participants finish or defer
their tasks, use the following for a focused work session. For an authorized
integrated full run, follow the final procedure above before collecting reports.

```bash
python3 "$RUNNER" freeze
python3 "$RUNNER" handoff > "$SPK_SWARM_SESSION.md"
python3 "$RUNNER" report > "$SPK_SWARM_SESSION.html"
```

## Trap index

Full text in `docs/agents/TRAPS.md`. 1–13 are the upstream Python/MLX engine's (history).

1. The pipeline is nondeterministic by default — glare is unseeded; disable it and grain to compare.
2. Measured profiles contain NaN — neutralise at build time, as the reference does.
3. `fastmath=True` deletes NaN checks — sanitise constants outside the loop.
4. Chunks must outnumber workers.
5. MLX is lazily evaluated — `mx.eval()` barriers at node boundaries.
6. float16 is not free — epsilon underflow, no speed gain; use float32.
7. colour-science silently promotes to float64.
8. Matching RMS can still change the look — check skewness.
9. Grain draws are i.i.d. — chunking them makes no seam; blurs need halos.
10. `skimage.transform.rescale` was a hidden 7 s at 45 MP — profile sub-steps.
11. Colour bugs are silent; a uniformly biased suite reports full confidence.
12. The input contract is where the product breaks — scene-linear in, decode at the door.
13. Spectral upsampling has a structural blind spot in purple.
14. The engine renders whichever *data* the app resolved — bundle first; stale, not absent.
15. A refactor that only moves code can still move the wire.
16. A check that exists on paper, in a configuration where it can never fire.
17. This machine is not a benchmark — check load, measure interleaved.
18. A slow render is not a fallback — arena reuse, setup caches, open-path copies.
19. Free is not idle — a freed buffer is reusable only after `flush`.
20. The transferred kernels disagree about matrix orientation — `row_major()` / `transposed()`.
21. The print balance evaluates its grey in sRGB — deliberate (`kMidgrayProbeColourSpace`).
22. Two wire parameters do not mean what the schema says (`lens_blur_um`, `dir_couplers_amount`).
23. A green parity suite is not a correct picture.
24. A test does not own `UserDefaults.standard` — inject a suite.
25. An `@Observable` `didSet` that writes to itself recurses.
26. A skipping suite and a full suite both report `0 failures`.
27. Every UI literal that reaches the drawable is in the working space.
28. A harness that keeps its own copy of a convention goes red for a change no node made.
29. `kCGImageDestinationEmbedThumbnail` does nothing for TIFF — read page 1 by index.
30. `exposure_compensation_ev` moves the negative and not the print.
31. Colour dies in the toe long before tone does.
32. AppKit offers a key to the menu before the focused text field.
33. Check actual display surfaces against export. The old test name was `SurfaceAgreementTests`.
34. Verify the queued frame and edit at export time. The old guard was `batchExporting`.
35. Locate variant edits in the library before working with sidecars.
