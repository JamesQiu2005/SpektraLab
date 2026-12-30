# AGENTS.md — working notes for AI sessions on SpektraLab

> **SpektraLab 2 is the Mac app in `app/SpektraLab`**: a Mac Catalyst app (SwiftUI and UIKit, with
> AppKit reached through the Objective-C runtime where Catalyst has no API of its own: the scroll
> wheel, the open and save panels) on this repository's engine, **the SpektraLab engine**
> (`engine/`). The 1.x app (`modern_UI/Spektrafilm`, SwiftUI + AppKit) is history: its sources
> are no longer in the tree, and `modern_UI/` keeps only the assets other platforms read
> (`modern_UI/README.md`). Where a document describes `modern_UI/Spektrafilm`,
> `Session`, `Tools/*.py` or `SpektrafilmTests` as the app, it describes 1.x.

The SpektraLab engine is a C++/Metal implementation derived from spektrafilm by Andrea Volpato
(GPL-3.0-or-later); the app is built around it. This file is the rules most tasks need; the detail
lives beside it:

- `docs/agents/TRAPS.md` — the 35 traps in full (indexed below by the numbers the code cites).
- `docs/agents/BUILD-AND-TEST.md` — environment, fixed experimental setup, parity harnesses,
  the 1.x app's capture/snapshot tools and open-path timing log, black and white.
- `app/SpektraLab/` — the app's own notes beside its sources (`ENGINE-WIRING.md`, `PAGES.md`,
  `PAIR-WIRING.md`, `MAC-LIBRARY-DATA.md`, `LOCALIZATION.md`) and its self-tests (`tools/*_selftest*`).
- `ARCHITECTURE.md` §0 (the map), §7 (the Mac app; §7.7 surfaces that show the frame, §7.8 export),
  §8 (the engine), Appendix A (the 1.x app, which `desktop/` cites as §7.x). Read trap 26 before trusting
  any green run, trap 33 before any green surface.

---

## What this repo is

> 不要为了修 rendering problem 去污染 material model。
>
> **Do not pollute the material model to fix a rendering problem.** A film or
> paper profile describes measured capability, not a control surface. Scene
> placement belongs before the film, output headroom belongs after the print,
> and the final look belongs in Layer 2. Fix the stage that owns the decision;
> never rewrite a measured response to hide a limitation in another stage.

- **One binary, no Python.** A C++/Metal engine (`engine/`) is compiled into the app behind a
  hand-written `extern "C"` surface. No CPU fallback exists: a slow render is never "falling back"
  (trap 18). A 45 MP full render is ~0.87 s.
- **The Python reference is not here.** The fork's `src/` is the oracle for `engine/tests/parity_*.py`
  and the only thing that can re-bake `engine/resources/` (tracked, so builds never need it).
  Both take an explicit `PYTHONPATH` — `docs/agents/BUILD-AND-TEST.md`.
- **The engine's data comes from the app bundle** (trap 14); `build_engine_mac.sh` lays it into
  `EngineResources/`, which the build copies into the app. A build that did not rerun it carries
  the previous resources, not none.
- **The wire contract is live.** `API-SPEC-callable-render-service.md` is cited by `params.cpp`,
  `engine.cpp`, `parity_schema.py`, `Params.swift` and the tests: **a wire change edits its section
  in the same commit.** `CONTRACT-frontend-backend.md` §1 (the wire) still holds; its §4 split is history.
- **Half the product is an interface.** `screenshots/` is the app as it renders, from the running app.
  Look at it before changing the canvas or the rails.

## Build and test

```bash
# the Mac app (what CI builds, .github/workflows/build.yml)
app/SpektraLab/tools/build_engine_mac.sh       # the engine for Mac Catalyst + its resources
cd app/SpektraLab && python3 gen_project.py    # the Xcode project, generated from the tree
xcodebuild -project SpektraLab.xcodeproj -scheme SpektraLab -configuration Debug \
    -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath build/DerivedData build

# the engine on its own (dylib for the parity harnesses, test drivers)
engine/build.sh all          # spektralab.metallib + static lib + libspektralab_engine.dylib + test drivers + bundle
engine/build.sh metallib     # just the kernels (after editing a .metal)
engine/build.sh bundle       # sync resources into modern_UI/…/Resources/engine (read by desktop/ scripts, engine/stage-host.sh)
```

`build_engine_mac.sh` compiles `engine/` exactly as `engine/build.sh` does (the same sources, `-O2`,
safe-math kernels for macOS 14, the app's floor since 2.4.2) for the Mac Catalyst target, because a Catalyst app cannot link a
plain macOS object; it leaves `build/engine-macosx/{libspektralab_engine.a, EngineResources/}`, which
`gen_project.py` links and copies into the app. Use Debug for development. Build Release for an authorized
release or a specifically requested Release check. Debug evidence cannot verify code behind build flags.

- **Regenerate the project after adding or removing a Swift file**, and rerun `build_engine_mac.sh`
  after adding an engine `.cpp` (it globs `engine/src/{core,gpu,pipeline}`). A missing Swift file
  reads as `cannot find X in scope`; a stale engine library as a link error.

### Choosing checks

- **Test the changed behavior.** From `app/SpektraLab`, start with `python3 tools/gate.py selftest --only <id>`.
  Show a new regression test failing before the fix and passing after it. Batch related IDs with commas.
  Rebuild the affected target when its inputs change. Documentation alone needs a diff and reference check.
- **Match coverage to risk.** Inspect the running app for visible changes. Check original-file safety for
  library writes, consumers for contract changes and engine parity for rendering changes. Keep the existing
  thresholds. Register new tests in `tools/selftests.json` or `tools/gate_components.json` and run
  `python3 tools/gate.py self-test` when the gate or its tables change.
- **Local commits and owner-approved local merges** can use focused evidence on the integrated revision.
  Do not run `change` or `full` solely to commit or merge locally. For wider coverage, preview
  `python3 tools/gate.py change --plan --changed <base>` first. Shared code and contracts reach every
  component. An unowned path can select the entire suite. If the plan exceeds the agreed scope, run the
  relevant checks directly and record the gap. A plan supplies no test result.
- **Coordinate once.** Use [one shared session](app/SpektraLab/tools/gate/SWARM.md) across worktrees.
  Set `SPK_SWARM_SESSION` for all participants and `SPK_SWARM_TASK` per worker. Wrap direct builds and SDK
  commands in `swarm.py run`. Workers build only what they need and run the smallest relevant check.
  One integrator owns shared checks on the combined work. At cutoff use `freeze`, `handoff` and `report`.
  Workers leave `change`, `full`, `release` and in-app checks to that integrator.
- **Rerun with a reason.** Check existing results against the source, build, arguments and fixtures.
  Rerun for changed inputs, missing coverage or a diagnosed invalid run. Keep failures visible. Never
  share binaries between worktrees. Record scope, summary, duration and outstanding checks in the commit
  or linked handoff. Keep private logs local.
  In the 2026-12-29 overnight JSON, 104 self-test commands took 14 min 13 s to run and accumulated
  108 min 43 s waiting. Waits overlap across workers. The lock serializes jobs without deduplicating them.
- **Upstream and release** require separate owner approval. Before promoting to upstream main, run one
  integrated `gate.py full`. For a release of the same revision, `gate.py release` already includes full
  coverage plus broken-rule checks. Use that once for both. Run `gate.py timing` separately on a quiet Mac.
  `swarm.py final` runs the full suite and is reserved for that explicit scope.
  [Build and test details](docs/agents/BUILD-AND-TEST.md) cover fixtures and skipped cases.
- **Read the duration and fixture count.** A full run normally takes minutes. Check for skipped inputs
  on a short run (trap 26). Verify the executable matches the source before diagnosing a surprising result.
  Exit 3 means incomplete.
- **Look at the running app.** A green parity suite is not a correct picture (trap 23), a green unit not
  a correct surface (trap 33), and offscreen snapshots cannot see a `CAMetalLayer`.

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
33. A green unit is not a correct surface — `SurfaceAgreementTests`.
34. The exporter writes whatever frame is open — check `batchExporting`.
35. Sidecars are not beside the photograph.

---

## Conventions

- **Match the file you are in.** Comments here explain *why* and record what
  was measured; keep that density. Swift is `@Observable` + `@MainActor` for
  model state, actors for anything shared across threads (`EngineClient`,
  `DiskCacheStore`, `PrintWriteback`). C++ is C++20, `noexcept` at the ABI.
- **Run `python3 gen_project.py` (in `app/SpektraLab`) after adding or removing a Swift file**, and
  `tools/build_engine_mac.sh` after adding an engine `.cpp`. A missing Swift file reads as
  `cannot find X in scope`; a stale engine library as a link error. (In 1.x both were
  `Tools/gen-project.py`.)
- **Anything that shows the frame gets a `SurfaceAgreementTests` case** (trap
  33). Anything that changes the open frame checks `batchExporting` (trap 34).
- **A test owns its inputs**: inject a `UserDefaults` suite (trap 24), copy
  fixtures before opening them (a develop writes a sidecar), never read the
  shared store for a persisted setting.
- **Measure, then claim.** A speed or memory claim comes with its measurement
  in the same message; memory is `footprint -p <pid>`, not RSS, which cannot
  see the Metal pool (`rfc020-measurement-traps`). This machine drifts —
  measure interleaved, never sequentially.
- **Releases are ad-hoc zips** by the user's decision (no Developer ID; do not
  re-propose). A fix that is not a release does not bump `MARKETING_VERSION`.
- **`screenshots/` must match the interface**; when it moves, say so in the
  commit. Captures are of the running app, not the snapshot harness; never
  resample the 1:1 grain capture. The main captures are the user's own
  (`Screenshot_v2.png`, the 2.2.0 Develop page, shown by both READMEs) —
  ask before replacing them.
  `Tools/capture-live.sh` force-quits every running SpektraLab — if the user
  has one open, launch a second copy by hand instead.
- **Do not delete the history, but do not follow it.** RFC-001…RFC-012 and
  traps 1–13 describe the Python/MLX engine that stayed upstream. They are why
  the port looks the way it does; their commands do not run here.

## Do not

- Do not push, and do not merge into `main`, without the owner's approval. **New work goes on a branch of its own
  in a worktree of its own** (`git worktree add -b <area>/<topic>-<date> .claude/worktrees/<topic> <base>`), cut
  from the latest release line, and **is committed there locally** with the evidence above. It is merged back
  into `main` only after the owner has checked it by hand and approved it.
- Do not leave a worktree behind. Once its branch is merged (or dropped by the owner), remove it:
  `git worktree remove .claude/worktrees/<topic>`, `git branch -d <branch>`, and its build products and scratch
  files with it (a debug build's `build/` is gigabytes). Never remove another session's worktree, or one whose
  branch holds commits that are not merged.
- Do not edit `AGENTS.md`, `ARCHITECTURE.md`, `API-SPEC-*` or `CONTRACT-*`
  without saying so first — they belong to nobody in particular, and a peer
  session may be reading them.
- Do not restore `tests/baseline/`. See "Fixed experimental setup" in `docs/agents/BUILD-AND-TEST.md`.
- Do not delete `Session.LoadClock` (the open-path instrument) or the
  `core=native-metal` line it prints.
- Do not remove the per-node `flush` in the pipeline's `SPK_NODE` macro, or the
  one between `Blur::mixture` components, as a batching optimisation — trap 19.
  They are what makes a freed buffer safe to reuse.
- Do not drop `-fmetal-math-mode=safe` / `-fmetal-math-fp32-functions=precise`
  from `engine/build.sh`, and do not move the kernels into the Xcode target
  (which compiles `MTL_FAST_MATH = YES`). `spk_metal_math_probe` will refuse to start
  the engine, which is the intended outcome, not a bug to work around.
- Do not "fix" `kMidgrayProbeColourSpace` to use the input colour space without
  reading trap 21 first.
- Do not tighten the render-parity bar to float32 epsilon: no GPU path over 21
  nodes meets it. It is 1/2550 = 3.9e-4, a tenth of an 8-bit step, by the owner's
  decision of 2026-12-23 (3e-5 until then): the direct passes that made a render
  2.6 to 8.7 times faster measure 3.1e-4 at worst. Do not loosen it further without
  the owner and a measurement (`ARCHITECTURE.md` §8.6).
- Do not add GPL-incompatible dependencies. The code is GPL-3.0-or-later; the
  profiles under `engine/resources/profiles/` are CC BY-SA 4.0 with separate attribution
  obligations.
- Do not change the spectral shape (81 × 5 nm), the profile data, or the
  log-exposure axis — every parity bar assumes them.
- Do not remove the `XCTExpectFailure(strict: true)` marker on the histogram
  case except in the commit that fixes the histogram (trap 33).
