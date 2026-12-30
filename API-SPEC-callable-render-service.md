# API Spec — Callable Render Service (implementation reference)

| | |
|---|---|
| **Status** | Reference for implementation. Not a rewrite of the engine — see `PRD-callable-render-api.md` for product rationale, this doc for exact call sequences. |
| **Which engine** | §1–§10 were written against the Python reference, `src/spektrafilm` (upstream), and its stdio service. From §11 on, the sections are the wire of **the SpektraLab engine** (`engine/`), the C++/Metal implementation derived from spektrafilm by Andrea Volpato (GPL-3.0-or-later), which the app compiles in and calls through the `spk_` C ABI. The rename changed no field, method or ABI symbol. |
| **Read this if** | You are the session building the Tauri-facing service, or the frontend that calls it. |
| **Probe evidence** | `tests/baseline/probe_callable_api.py` — run it, results below are from an actual run, 2026-08-25, on the 16 MP reference image. |
| **Date** | 2026-08-25 |

This document exists because the PRD's §11 open questions turned out to be
answerable by reading and running the existing engine, not by designing new
engine surface. Everything below was verified against `src/spektrafilm`, not
assumed. Where a claim is "confirmed", it means: read the source, or ran it,
or both — file:line citations are given so you can re-verify after the code
moves.

---

## 1. The three calls that matter, mapped to engine code

Do not build a new abstraction layer. `SimulationPipeline` already has the
three primitives a render service needs:

| service call | engine call | confirmed |
|---|---|---|
| `open` | `pipeline = SimulationPipeline(digest_params(params)); negative = pipeline.process(image, inject=Tap.RGB_IN, collect=Tap.CMY_FILM)` | `pipeline.py:107-142`, `topology.py:125-215`. Live in production: `scripts/scan_negative_demasked.py:142`. |
| `reprint` | mutate `pipeline.enlarger.*` / `pipeline.print_render.*` / `pipeline.scanner.*` **in place on the same `pipeline` object**, then `pipeline.process(negative, inject=Tap.CMY_FILM, collect=Tap.RGB_OUT)` | Bit-exact equivalence to a from-scratch full render with the same params, verified below (§2). |
| full render (shoot-side change) | new `SimulationPipeline(digest_params(new_params))`, `pipeline.process(image)` (defaults: `inject=RGB_IN`, `collect=RGB_OUT`) | Standard path, unchanged. |

`SimulationPipeline.process`'s `inject`/`collect` kwargs are the entire
mechanism. `TapsParams` (`runtime/params_schema.py:208-217`) even carries
these as schema fields already, so a params-delta JSON patch can set them
directly instead of the service special-casing tap selection.

**Do not use `Pipeline.soft_update()`** (`pipeline.py:166-195`) for the
service's `reprint`/`set_params`. It's a narrower, older mechanism — in-place
field mutation plus a recompute of the midgray print-balance reference, no tap
re-seeding — that the current `spektrafilm_gui` doesn't even use (see §3). It
predates the tap-alias system `prune_identity_nodes` builds and can drift from
it. Build on `inject`/`collect` instead; it is what `scan_negative_demasked.py`
already validates in production.

---

## 2. Confirmed: reprint is cheap AND bit-exact — with one caveat

Ran `tests/baseline/probe_callable_api.py --no-matrix` on the 16 MP reference
(`tests/baseline/_DSC2439_16mp_linear_prophoto.tif`), grain and glare disabled
(see caveat below):

```
open (rgb_in -> cmy_film):          2.65s
reprint (cmy_film -> rgb_out):      3.15s
full re-render (rgb_in -> rgb_out): 5.05s
max abs diff:  0.000e+00
mean abs diff: 0.000e+00
reprint speedup vs full render: 1.6x
RESULT: PASS
```

Bit-exact, not just close. This is the strongest evidence the PRD's cache
architecture (§2-3) is sound: `reprint` really is "the same computation,
minus the film-side nodes", not an approximation.

**Caveat — grain and glare are unseeded by design (RFC-002 / RFC-008).**
`settings.grain_sampler = 'stochastic'` draws a fresh Poisson realisation on
every independent `SimulationPipeline` construction; glare does the same. Two
independently-built pipelines with identical params will *not* be pixel
identical unless both are disabled, or unless the same pipeline instance is
reused for both draws being compared (which `reprint` naturally does — the
grain realisation is already baked into the cached `Tap.CMY_FILM` negative
and is not re-drawn on reprint, since the film-side nodes don't fire). In
other words: **within one session, reprint is grain-consistent for free**
(the whole point of caching the negative) — the equivalence *test* just has
to disable stochastic sources to compare against an independently-built
full-render pipeline, which draws its own separate grain. Don't read the
15 MP/16 MP timing numbers above as the real product budget — see PRD §6 for
that; this run's numbers are just proof of the caching mechanism, not a perf
budget (they're CPU/current-repo-state dependent).

**16 MP full-render absolute time (~5-7s here) is faster than the PRD's
45 MP number (24.3s) as expected** — but note this run used
`working_precision` and `spectral_backend` defaults from `init_params`, not
necessarily the RFC-007/008-tuned settings the 45 MP number was measured
under. Don't use this run's absolute seconds for the §6 tier decision;
re-measure at 45 MP with the settings the service will actually ship with.

**Why `reprint` has to be the grading path, not just the fast one.** Tested
directly: is a print-referred tap (`Tap.SCAN_RGB`) linearly gradable if
exported and pushed with a flat gain, the way an external tool (Photoshop,
Lightroom) would push an exposure slider? No. Rendered the same frame two
ways, both +1 stop brighter in the same direction: (a) the physically
correct way — `pipeline.enlarger.print_exposure = 0.5` (paper convention:
*less* enlarger exposure prints *brighter* — the opposite of the "more
exposure = brighter" intuition that holds for camera exposure, worth
flagging for anyone building the print-side UI copy), re-rendered from the
cached negative via `reprint`; (b) the naive way — the baseline `SCAN_RGB`
array multiplied by a flat ×2 gain, then continued through the rest of the
pipeline. Mean abs diff 0.126, max 0.343 — not a rounding difference. Visibly:
the correct version compresses the sky/highlights as exposure goes up (the
paper's shoulder responding nonlinearly, exposure-dependently); the naive
gain just scales every pixel uniformly and keeps the original contrast
ratio, so it never reproduces that highlight rolloff. **A flat/linear grade
on exported print-referred pixels will not match what the physical model
would have produced at that exposure** — which means `reprint` isn't only
the fast path for print-side edits, it's the *only correct* one. Do not
build (or let a frontend build) a "grade the exported print TIFF externally"
workflow expecting it to match `reprint`'s output; the two are not
interchangeable, by physics, not by implementation gap.

**But the print+scan chain *is* representable as a 3D LUT, and that's a real,
measured, different thing from "gradable."** A LUT doesn't let you grade —
it lets you *preview* a specific stock's look cheaply, matching how real DI
grading actually works: a colorist works on wide-latitude scan/negative data
while *viewing* it through a live-composited print-emulation LUT, baked into
the deliverable only at final export. Checked whether `Tap.CMY_FILM ->
Tap.RGB_OUT` is representable that way here: every node in the chain is
pointwise under default params (`printing.expose.print_exposure` is spatial
only via the diffusion filter, off by default; `scanning.scanner_blur` /
`scanning.unsharp` are off by default) **except `scanning.glare`, which is
spatial+stochastic and is ON by default** — a 3D LUT structurally cannot
represent it.

**Shipped, not just prototyped (2026-08-25).** `scripts/bake_all_print_luts.py`
bakes a 33³ LUT for **all 8 print stocks** in the profile library (checked
directly: `fujifilm_crystal_archive_typeii`, `kodak_2383`, `kodak_2393`,
`kodak_ektacolor_edge`, `kodak_endura_premier`, `kodak_portra_endura`,
`kodak_supra_endura`, `kodak_ultra_endura` — every profile with
`info.stage == "printing"`), one `pipeline.process(grid, inject=Tap.CMY_FILM,
collect=Tap.RGB_OUT)` call per stock over a 35,937-point density grid sized
to *that film's own* characteristic-curve range (not one test photo's
observed range, so the shipped LUT is valid for any negative from that
film, not just the frame it happened to be tested on). Output:
`src/spektrafilm/data/luts/print_preview/<print_stock>.{npz,json}`, ~370 KB
each, all 8 baked in **0.71 s total**.

**Pairing note, checked against the data, not guessed:** each film profile
declares its own `info.target_print` — `kodak_portra_400 → kodak_portra_endura`,
`kodak_vision3_250d → kodak_2383`, `fujifilm_pro_400h →
fujifilm_crystal_archive_typeii` are all explicit in the profile JSON. Five
print stocks have no film that declares them as `target_print`
(`kodak_2393`, `kodak_ektacolor_edge`, `kodak_endura_premier`,
`kodak_supra_endura`, `kodak_ultra_endura`) — each shipped LUT for those is
paired with a reasonable default (`kodak_portra_400` for the orphaned Kodak
still papers, `kodak_vision3_250d` for `kodak_2393` — same product family as
`2383`), marked `"declared_pairing": false` in that LUT's own `.json`
sidecar. **The LUT is coupled to both the paper's curve and the negative's
dye spectra** (`_film_cmy_to_print_log_raw` uses the film's own
`channel_density`/`base_density`) — it is not purely a property of the
print stock, so applying a shipped LUT against a film it wasn't paired with
is an approximation with unmeasured error. Flagged in `HANDOFF-PRINT-LUT.md`
as the open question for the next session, not resolved here.

**Real deliverable produced end to end**, not just a comparison sheet:
`scripts/apply_print_lut.py` loads a shipped LUT and a real RAW, renders
the negative, applies the LUT, and writes a genuine TIFF —
`tmp/Test_image/out/_DSC2484_kodak_2393_via_lut.tif`, 15.03 s total (10.51 s
negative render + 4.51 s LUT apply) on the 45 MP dehancer-comparison frame,
against ~19.5 s for the full print+scan render on the same frame. Verified
correct against the same-pipeline-instance ground truth (not an
independent, differently-grained render — that comparison gave a
misleadingly large 0.05 mean diff purely from two unseeded stochastic grain
draws, the same "must disable grain to isolate other differences" trap this
session hit before): **mean abs diff 0.0017, max 0.174**, matching the
original single-stock prototype exactly.

**New API method, added to `PRD-callable-render-api.md` §7.3:**
`preview_stock_lut` — `{session_id, print_stock, film_stock?}` →
`{preview_path, lut_source, apply_ms}`. Applies a shipped (or, if none
exists for that pair, freshly-baked — baking is cheap enough, ~0.01-0.25s,
to be a legitimate fallback) LUT to the session's cached negative. This is
explicitly **not** `reprint`'s replacement — no `params_delta`, can't
represent exposure/filter-pack changes, skips glare entirely. It exists so
a frontend can let a user flip between stocks/looks near-instantly before
committing to a real render; see the PRD for the full contract and the
glare tradeoff reasoning.

`SpectralLUTService` (`use_enlarger_lut`/`use_scanner_lut`) already did a
narrower version of this for the spectral-integral sub-steps only; this
widens the same technique to the whole print+scan chain, output tap
included.

---

## 3. Current GUI does not use either cheap path

`spektrafilm_gui/controller.py:644` calls `self._runtime_simulator.process(image_data)`
with no `inject`/`collect` and no `soft_update`. Every slider nudge in the
existing Tk/napari frontend re-runs the full pipeline. This is why the user
describes it as unusable for interactive work, and it's the concrete baseline
the new service should be measured against — "faster than the current GUI"
is a low, well-defined bar; "faster than the §6 tier for the interaction it's
driving" is the real target.

---

## 4. Mandatory vs toggleable parameter layers (for the frontend)

This is the frontend contract, grounded in what the engine actually gates and
verified visually via `tests/baseline/probe_callable_api.py` (contact sheet
at `tests/baseline/out/callable_api_probe/contact_sheet.png`, 8 labeled
variants, 16 MP reference image, rendered 2026-08-25).

**Corrected 2026-08-25: the first version of this contact sheet was visibly
wrong (flat, hazy, low-contrast) and it was a bug in the probe script, not
the engine — worth recording so it isn't re-litigated.** `io.output_cctf_encoding
= True` means the pipeline's own `scanning.cctf` node (`pipeline.py:317-322`)
already applies the display OETF before `process()` returns — the array is
already gamma-encoded. The probe's PNG display helper applied a *second*
`**(1/2.2)` gamma on top for "display", which raises every value toward mid-
grey and crushes contrast — this is a double-encoding bug, not a color-
management bug, and it only ever affected the probe's own contact-sheet PNG,
never the TIFF/EXR the engine actually writes. Also corrected in the same
pass: the probe was set to `output_color_space="sRGB"`; this project's
reference convention is ProPhoto RGB in / **Display P3** out (matches
`tests/baseline/out/compare_rfc004_p0_p1_p2_displayp3.png` and
`run_reference.py`'s own defaults), so the probe now renders Display P3 and
the contact-sheet PNG converts P3 primaries to sRGB primaries
(`colour.RGB_to_RGB(..., apply_cctf_decoding=True, apply_cctf_encoding=True)`)
purely for correct display in a plain, non-color-managed PNG viewer — the
saved `variant_NN.tif` files stay in Display P3, matching the product's real
output. **Lesson for whoever writes the service's own preview/thumbnail path:
never hand-roll a gamma curve on an array that already went through
`output_cctf_encoding`; either display it as-is (already encoded) or convert
primaries only, never re-apply an OETF.**

| layer | mandatory? | what "off" means in the engine | confirmed in contact sheet |
|---|---|---|---|
| **film + paper stock** | **mandatory** — `RuntimePhotoParams.film`/`.print` are non-optional constructor args and `__post_init__` raises `TypeError` if either isn't a `Profile` (`params_schema.py:282-286`) | N/A — no "off" state exists | variant 1 (film/paper swapped `kodak_portra_400`/`kodak_portra_endura` → `kodak_ektar_100`/`kodak_ektacolor_edge`) visibly changes color response — confirms stock selection actually propagates to the render, not just metadata |
| **enlarger (printing stage)** | optional, as a *whole stage bypass* | `io.scan_film = True` skips the entire printing stage and scans `Tap.CMY_FILM` directly (`pipeline.py:325-341`) — this is the real "disable the enlarger" toggle, not a per-param flag | variant 2 — dramatically different (raw orange negative, inverted tone) because it's genuinely a different pipeline path, not the same print with the enlarger's contribution zeroed. **UI implication: don't expose this as a subtle checkbox; it changes what the artifact *is*** (a scanned negative vs a printed positive), matching PRD §9's demask-negative distinction |
| **scanner** | optional per-correction | `scanner.white_correction`, `scanner.black_correction` (bool), `scanner.unsharp_mask` (tuple, `(0,0)` = off), `scanner.lens_blur` (float, `0` = off) — no single master switch | variants 3 (on) vs 4 (off) — visibly different tonal range/sharpness, confirms these flags reach the render |
| **grain** | optional | `film_render.grain.active` + `.sublayers_active` (both bool) | variant 5 — looks like a no-op at contact-sheet thumbnail scale, but is not: pixel diff against baseline is mean 0.011 / **max 0.52** (measured directly on `variant_00.tif` vs `variant_05.tif`, full res, Display P3). It's real, high-frequency, and gets averaged away by thumbnail downsampling. **Always check 100% crops for grain, never the contact sheet** — the thumbnail will make a working toggle look broken. |
| **halation** | optional | `film_render.halation.active` (bool) | variant 6 — same story: mean diff 0.017 / **max 1.21** against baseline, invisible at thumbnail scale on this flat-lit studio frame because halation is highlight-driven (see PRD §5's halation-boost note) and this frame has no strong specular/backlit source. Confirmed working, just not visible in the grid — **re-test on a frame with a bright practical light or backlit edge if a human needs to visually confirm it, don't rely on this contact sheet for that.** |
| **hue** | **does not exist — do not add one** | no code path | variant 7 uses `enlarger.y_filter_shift`/`m_filter_shift` (the physically real "color mood" lever) instead — visibly a magenta/green cast, correctly not framed as "hue" in the UI copy. See PRD §5's dedicated hue note for the reasoning: color is produced by the spectral dye simulation, not graded, so a generic hue/saturation slider would be the same category of dishonesty as the gain/temp/tint non-goal already in the PRD. If a future session is asked for a "color" slider by a designer who doesn't know this, point them at the filter pack + stock picker, not a new HSV node. |

**Test-writing note for whoever wires this into `set_params`/`params_schema`
validation (PRD §8):** film/paper should be validated as required fields at
the transport-schema level (reject a request missing either, don't let it
fall through to a `TypeError` from `__post_init__`). Every other toggle in
the table above is a normal optional field with an engine-defined default —
the schema's `default` annotation (PRD §8) should match the `dataclass`
default in `params_schema.py`, not be re-decided by the frontend.

---

## 5. Stock choice is not a neutral default — measured, not assumed

Every render this session, across the whole dataset benchmark, used
`kodak_portra_400` / `kodak_portra_endura` — a **still-photo consumer**
negative/paper pair — as the unexamined default. Worth flagging explicitly
for whoever builds the stock picker: **this repo already ships the actual
Kodak theatrical release-print stock**, unused until this point.

- `data/profiles/kodak_2383.json` / `kodak_2393.json` — "Kodak Vision 2383" /
  "Kodak Vision Premier 2393", `info.use = "cine"`, `viewing_illuminant =
  "K75P"` (the real theatrical-projector illuminant standard, not a photo
  viewing condition). These are the print stocks the majority of theatrical
  film prints were actually struck on.
- `data/profiles/kodak_vision3_{50d,250d,200t,500t}.json` — the matching
  Vision3 **cine camera negative** stocks (daylight/tungsten pairs), the
  correct negative to pair with 2383/2393 rather than a still-photo negative.
- Provenance is documented in-repo, not assumed: every profile's `metadata.datasource`
  states plainly — *"Film/photo-paper: Kodak and Fujifilm data-sheets,
  scientific publications, and technical material... all data publicly
  available."* This is digitized published sensitometric data, not a
  reverse-engineered LUT grab, and it's CC BY-SA 4.0
  (`license/SPEKTRAFILM_LICENSE.txt`), not something requiring separate licensing to
  ship.

**Measured, not just theorized — the two pairings produce a visibly
different result on the same negative-side image.** Rendered the same frame
through both:

| | still-photo default | real cine pair |
|---|---|---|
| film / print | `kodak_portra_400` / `kodak_portra_endura` | `kodak_vision3_250d` / `kodak_2393` |
| character | cooler, this session's baseline throughout | visibly warmer — richer stone/skin tones, golden cast on skyline highlights, different overall contrast |

Side-by-side: `tmp/Test_image/out/still_vs_cine_stock.png`. The difference is
not subtle — this is two different, both-authentic renderings of the same
capture, and **which one a frontend defaults to is a real product decision**,
not an implementation detail to leave at whatever `init_params`'s hardcoded
default happens to be. At minimum: the stock picker (film × paper, §4's
mandatory pair) needs cine stocks as first-class options alongside
consumer-photo ones, not buried as an advanced/hidden choice, since for a
user chasing "the film look" in the cinema sense, the cine pair may be
closer to what they actually mean by that phrase than the still-photo
default this whole session quietly assumed.

---

## 6. Multi-tier resolution architecture — measured, not projected

The frontend needs three resolution tiers, not two: a live-edit tier for
slider drag, a preview tier large enough to actually judge grain/halation
(per §4's finding — both are invisible at small scale, so "preview" must be
big enough to read them), and the real full-resolution export. Measured on
the 16 MP reference image, M-series Mac, `spectral_backend='mlx'`:

| tier | resolution | mechanism | measured time | measured peak RSS |
|---|---|---|---|---|
| **live-edit** | 2 MP (e.g. 1154×1732) | full render (film+print+scan), `gpu_backend=''` (CPU dispatch) | **1.17 s** | 1.39 GB |
| **live-edit, reprint only** | 2 MP | `reprint` from cached negative (`inject=Tap.CMY_FILM`), `gpu_backend=''` | **~390 ms** warm | — |
| **live-edit, reprint only, GPU+f32** | 2 MP | same, `gpu_backend='mlx'`, `working_precision='float32'` | **~260 ms** warm | — |
| **preview** | 8 MP (e.g. 2308×3465) | full render | **3.60 s** | 3.59 GB |
| **full** | 45 MP | full render (cited from RFC-008 Part B, not re-measured this session — re-measure at the settings the service actually ships with, see PRD §6) | 24.33 s | 12.34 GB |

**Reading these numbers against PRD §6's interaction tiers:**
- Full-pipeline 2 MP (1.17 s) does **not** hit the "<100ms real-time drag"
  tier — a shoot-side param change (which invalidates the negative and must
  run the full pipeline even at preview res) lands in PRD §6's
  "100ms-500ms: drag with down-res preview, release for full frame" tier, or
  worse, at 2 MP.
- **`reprint`-only at 2 MP (260-390 ms warm) is the number that actually
  matters for the primary interaction** — PRD §0's "sliders exist to
  *override* the auto-solve" model means print-side sliders (exposure,
  filter pack) are the sliders a user drags continuously, and those go
  through `reprint`, not a full render. This is close to real-time already
  and is the strongest argument for building `reprint` on `inject`/`collect`
  (§1-2) rather than anything else — it's the only path in this table with a
  realistic shot at feeling instant.
- Getting shoot-side changes (which do invalidate the negative) under
  100-500ms at usable preview resolution is the actual open engineering
  problem, not something these numbers solve. `warm-up`/JIT costs (numba,
  ~0.4s first-call) are separate from these steady-state numbers — reuse one
  long-lived pipeline object across a session, not a fresh
  `SimulationPipeline()` per request, or every request pays JIT again.

**Three concrete resolution tiers for the service, following from the
table:**
1. **Live-edit (2 MP or smaller):** always driven by `reprint`
   (`inject=Tap.CMY_FILM`) against a *preview-resolution* cached negative —
   not the full-res one. This means the service caches **two** negatives per
   session, not one: a small one for drag-responsiveness, and the real one
   at working resolution for `export`. Re-render the small negative only
   when a shoot-side param changes (rare, by PRD §0's own design — "sliders
   exist to override the auto-solve", implying most drag interaction is
   print-side).
2. **Preview (8-12 MP):** the tier a user checks grain/halation at before
   committing to a full export. Given §4's finding that these effects are
   easy to miss below 100% crop, this tier exists specifically so a user can
   *see* what they're toggling, not just get a faster preview of color.
   Consider a "zoom to 100%" affordance in this tier rather than only ever
   showing the whole downscaled frame — the whole point is to catch grain
   and halation, which downscaling itself partially erases.
3. **Full (working resolution, up to 45 MP):** `export` only, always shown
   as a progress state per PRD §6, never blocking.

## 7. Memory budget and disk-spill cache design

**Problem this section is for:** PRD §7.2 scopes the service to "one
service, one session, one workspace" — a single open image at a time. Even
within that single-image scope, the three-tier design in §6 above means the
service now holds **multiple resident buffers simultaneously**: a live-edit
negative (2 MP), a preview negative (8-12 MP), and the working-resolution
negative (up to 45 MP), plus whatever the last few `reprint` outputs were if
the frontend wants instant undo/redo across print-side history. At 45 MP a
single float32 RGB buffer is ~0.54 GB (PRD §7.4); the negative tap is the
same order of magnitude. None of this is the "10+ open images" problem a
general asset-management cache would solve — it's "a handful of same-image,
different-resolution/different-history buffers," which is a much smaller and
more tractable problem than a general LRU-over-everything cache.

**Design: a small, explicit, capacity-bounded buffer table, not a generic
cache.**

- The service tracks a fixed, named set of resident buffers per session:
  `{live_negative, preview_negative, working_negative, last_export}` plus a
  bounded ring of recent `reprint` outputs for undo (size configurable,
  default small — e.g. 8 entries at live-edit resolution only, never at
  working resolution).
- Each buffer has a declared resolution tier, so the memory cost is
  predictable up front, not discovered at runtime: live (2 MP) + preview
  (8-12 MP) + working (up to 0.54 GB at 45 MP) + a small undo ring is on the
  order of 1-2 GB total resident — nowhere near the 12+ GB single-render
  peak PRD §6 already documents, because these are cached *taps*
  (post-film-side, pre-print), not the ~7 live intermediate buffers a single
  `run_topology` call holds transiently (and which `free_taps` already frees
  as it goes — see `topology.py:143-149,201-204` — that part of the memory
  story is already handled by the engine, don't re-solve it at the service
  layer).
- **Spill policy:** when the *working-resolution* negative is not the active
  render target (user is dragging live-edit sliders, hasn't touched a
  shoot-side param in N seconds), write it to the session workspace as a
  `.npy` (not re-encoded — a raw dump, so reload is a `mmap`/`np.load`, not a
  decode) and drop the in-memory reference. Reload it lazily the moment
  `export` or a resolution-tier switch needs it. This is the "manually dump
  to disk past a cap" mechanism — but scoped to one specific, predictable
  buffer (the working negative), not a generic cache eviction policy,
  because there's only ever one session and a small, known set of buffers to
  manage.
- **Hard cap as a backstop, not the primary mechanism:** track process RSS
  (same `resource.getrusage(...).ru_maxrss` used throughout this repo's own
  benchmarking scripts, e.g. `tests/baseline/run_reference.py:24-26`) and if
  it crosses a configured ceiling (e.g. 80% of a conservative fraction of
  system RAM), force-spill the working negative and the undo ring
  immediately, before starting the next render — never let a render *start*
  against a buffer table that's already near the ceiling, since PRD §7.6
  already establishes single-flight (one render at a time), so the check has
  a clean place to run: at the top of every service method that's about to
  call `pipeline.process`.
- **What NOT to build:** a general LRU cache with arbitrary keys, TTLs, or
  multi-image eviction. That's solving a multi-session/multi-image problem
  this PRD explicitly doesn't have (§7.2's "one session" scope). If a future
  version adds roll/contact-sheet batch handling (PRD §4, batch solve), that
  is the point to revisit this section — not before, and it should be a new
  RFC, the same way RFC-009 is a new RFC for the fast-look path rather than
  a quiet addition here.

## 8. Experimental non-physical fast-GPU look path

See `rfc/RFC-009-experimental-fast-gpu-look.md` for the full writeup. Short
version: a from-scratch, all-MLX path (`scripts/experimental_fast_gpu_look.py`)
that skips the spectral integral, the measured characteristic curves, and the
Poisson grain model entirely — 202 ms / 1.09 GB peak RSS at 16 MP against the
real pipeline's ~7 s / several GB, a genuine ~35x speedup, **but the
prototype's specific look is flat and lower-contrast than the real pipeline**
(side-by-side: `tests/baseline/out/experimental_fast_gpu_look/comparison.png`)
and needs real color-grading iteration before it's worth shipping, not
another engineering pass. If it ships, it must be an explicit, clearly-labeled
opt-in `render_mode`, never a silent fallback or a "fast preview" default —
see RFC-009 §0, §3.

## 9. Re-running the probe

```
python tests/baseline/probe_callable_api.py                  # both checks
python tests/baseline/probe_callable_api.py --no-matrix       # equivalence only (~15s)
python tests/baseline/probe_callable_api.py --no-check-reprint # contact sheet only (~50s)
```

Outputs land in `tests/baseline/out/callable_api_probe/`:
`contact_sheet.png` (labeled grid, for eyeballing), `variant_00..07.tif`
(full-res float32, for 100% crops — needed for grain/halation per the table
above), `reprint_vs_full.exr` (the diff image, all-zero on a pass).

This script is deliberately **not** part of the pytest suite — it makes no
engine behavior changes, so there's nothing to gate strictly; it's a probe to
re-run by hand whenever the reprint mechanism or the mandatory/optional
param table above is in question, e.g. after a future engine change touches
`run_topology`, `prune_identity_nodes`, or any of the enlarger-service
attribute reads this doc's §1-2 depend on staying live-mutation-safe.


---

## 10. The service, as built (2026-08-25)

`src/spektrafilm/service/` implements §1's routing table and PRD §7.3's
thirteen methods. It renders nothing itself — every method is a routing
decision over engine calls that already existed.

```
spektrafilm/service/
  errors.py      PRD §7.7 taxonomy: user / resource / bug (+ Cancelled)
  schema.py      PRD §8 versioned transport schema, delta validation, layer map
  session.py     tiers, cached negatives, the on_fire cancel/progress hook
  service.py     the 13 methods
  transport.py   stdio JSON-RPC 2.0, single-threaded by design
  __main__.py    python -m spektrafilm.service [--workspace DIR]
```

Run it: `python -m spektrafilm.service --workspace /tmp/ws`, then write
JSON-RPC lines to stdin. Tests: `tests/test_service.py` (27).

### 10.1 The landmine §1 did not spell out

> `SimulationPipeline.__init__` does `self._params = copy.deepcopy(params)`
> (`pipeline.py:37`).

§1 says to mutate "`pipeline.enlarger.*` … **in place on the same `pipeline`
object**", which is correct — but the emphasis lands on *same object* when the
load-bearing word is *`pipeline`*. Mutating the `RuntimePhotoParams` the
pipeline was **built from** does nothing: the pipeline is reading its own deep
copy and never looks at the original again. The first cut of the service did
exactly that, and the failure mode is nasty — every method returns success,
every render runs, the timings look right, and **the sliders silently do
nothing**. It was caught by asserting that reprint output equals a full render
(§2's own check, ported into `tests/test_service.py`), which is the argument
for keeping that check as a test rather than a probe.

Two regression tests now assert *pixels move* when a delta is applied, one per
path, because "the call succeeded" is not evidence here.

### 10.2 Which params are live-mutable, and what the rest cost

`schema.LIVE_MUTABLE` is deliberately four fields — `print_exposure`,
`m_filter_shift`, `y_filter_shift`, `preflash_exposure` — the ones §1/§3
verified. Everything else drops the pipeline and rebuilds it on next use,
because construction derives state that in-place mutation would leave stale:
the print-balance midgray reference, the `io.scan_film` topology branch, and
the `prune_identity_nodes` set (a node pruned at `sigma == 0` does not come
back when you raise sigma on a live object).

That conservative default is nearly free: **pipeline construction measured
18.8 ms** against a 190 ms live-tier reprint. The cached *negative* — the
expensive artifact — survives a rebuild; only a shoot-layer change drops it.
Do not "optimise" this by widening `LIVE_MUTABLE` without re-running the
reprint-equivalence test for each field added.

### 10.3 Measured, end to end, on `_DSC2439.NEF` (45.75 MP)

| call | time | path |
|---|---|---|
| `capabilities` / `params_schema` | 4–45 ms | — |
| `open` (RAW decode + live negative) | 6.98 s | film side at live tier |
| `solve` (exposure + filter pack) | 100 ms | `measure_autoexposure_ev` + neutral DB |
| `reprint` (live tier, warm) | **193–199 ms** | `inject=CMY_FILM` |
| `preview_stock_lut` (live tier) | **4–10 ms apply** | Metal trilinear kernel |
| `preview_render` (preview tier, cold negative) | 2.39 s | film side + print side |
| `export` (45 MP, cold negative) | 13.9 s | full render |
| `set_params` | <1 ms | routing only |

`reprint` at 193 ms is the number that matters — §6 called it "the number
that actually matters for the primary interaction", and it is now what the
service actually does on a print-side slider drag.

### 10.4 Deliberate limitations, stated not hidden

- **`cancel` cannot arrive mid-render on the stdio transport.** Requests are
  handled one at a time on the main thread, on purpose (numba's `workqueue`
  layer is not threadsafe — §10.5). The hook works and is tested; delivering
  it during a render needs a second connection or a socket transport whose
  reader thread touches only the progress record.
- **`preview_stock_lut` only serves shipped LUTs.** PRD §7.3 allows a
  bake-on-demand fallback (`lut_source: "baked"`); the service returns a
  `no_lut_for_stock` user error instead. Baking is cheap (0.01–0.25 s) so this
  is a small gap, but it is a gap.
- **No disk spill.** §7's spill policy for the working-resolution negative is
  not implemented; the service holds what it holds.
- **One session at a time.** `open` releases the previous session, matching
  PRD §7.2's scope.

### 10.5 numba in a long-lived process — measured

The question is whether numba suits a persistent backend at all. Measured in
one process (1 MP live tier, 12 consecutive reprints):

| | |
|---|---|
| `import spektrafilm.service` | 1.76 s (matches HANDOFF-IPC §3's 1.78 s) |
| first render, warm numba disk cache | 0.48 s |
| steady-state reprint | 137–155 ms, **no upward drift over 12 renders** |
| peak RSS | 0.53 → 0.57 GB, **flat — no leak or creep** |
| threading layer | **`workqueue`** — `tbb` and `omp` are both absent from the venv |

So: yes, numba is fit for a persistent process. The JIT cost is one-time and
already disk-cached, and nothing accumulates. The catch is the threading
layer: `workqueue` is numba's fallback, and it is the one that aborts the
*process* on concurrent or nested entry into a `parallel=True` kernel. That is
not a latent risk to be fixed later — it is the reason the transport is
single-threaded, and installing `tbb` is the only thing that would change that
calculus (untested here; it would need its own measurement pass, and TBB is
also the layer that makes nested parallelism safe, which would unblock
`parallel_pointwise` wrapping fused kernels — see RFC-007 §8.5).

## 11. RFC-024 virtual contrast mask — wire fields (2026-09-23)

Six native-only fields, all **print layer** and **not live**. A mask edit costs
a pipeline rebuild plus a reprint of the cached negative. It never re-develops
the negative: `negative_was_cached` is 1 on the reprint that follows.
`parity_schema.py` pins them in `NATIVE_ONLY`.

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `contrast_mask_active` | `print_render.contrast_mask.active` | bool | `false` | — | the switch; `false` keeps the unmasked dispatches exactly (byte-identical to the pre-RFC build) |
| `contrast_mask_highlights` | `…contrast_mask.highlights` | float | `0.0` | 0–3 | stops by which a low base exposure (**print highlight**) is raised, read 4 stops past the knee; `0` disables the branch exactly |
| `contrast_mask_shadows` | `…contrast_mask.shadows` | float | `0.0` | 0–3 | the same for high base exposures (**print shadows**), which are lowered |
| `contrast_mask_core` | `…contrast_mask.core` | float | `1.0` | 0–3 | half-width, in stops about the negative's mid-grey, of the identity core |
| `contrast_mask_scale` | `…contrast_mask.scale` | float | `0.03` | 0.002–0.12 | the base extractor's sigma as a fraction of the frame's long edge (tier-independent) |
| `contrast_mask_scheme` | `…contrast_mask.scheme` | str | `"gaussian"` | `gaussian` | the base extractor, by name; the classic unsharp mask is the only product scheme |

**Changed 2026-09-24, by the user's decision, before any client depended on
it:** `contrast_mask_edge_aware` (bool) is gone. It is replaced by the
`contrast_mask_scheme` enum. The guided base behaved like the excluded
per-pixel arm at its fixed threshold (RFC-024 §12.4), so it is research-only:
`SPEKTRALAB_MASK_GUIDED=1`.

The scale range narrowed from 0.001–0.25 to 0.002–0.12, for two reasons:
- Below about 4 ÷ the preview's long edge, the live tier caps the analysis
  grid, and the canvas stops matching the export.
- At 0.25 a live edit cost 161 ms.

Measured on a 45 MP frame with a 2560 px preview:

| scale | live edit, mask off | live edit, mask on | full reprint, mask off | full reprint, mask on |
|---|---|---|---|---|
| 0.008–0.12 | 18 ms | 24–25 ms | 164 ms | 221 ms (0.03) |
| 0.004 | | 30 ms | | |
| 0.002 | | 61 ms | | 274 ms |

The defaults are placeholders, not recommendations. Every control is the
user's, and no values are calibrated (RFC-024 §12.5).

With `active` and at least one non-zero amount, and only for ordinary
negative-to-paper printing (it is ignored under `scan_film`, on a positive
print material, and in `lut_mode`), the print run has one extra whole-frame
analysis step, and `printing.expose.enlarger_spectral` is replaced by
`printing.expose.contrast_mask` (the nodes' way; since 2026-12-27 the direct print adds the same gain
inside its own pass and a render's timings name `printing.direct`, but under EDR: `ARCHITECTURE.md` §8.11). That node is pointwise and bands under
`striped`, and its output is byte-identical to the un-striped render. The
masked exposure is `P·[2^δ·A + F]`: the gain applies to the image exposure
before the existing pre-flash `F`, and `print_exposure` `P` keeps its meaning.
The print LUT and DI paths (`spk_print_lut_table`, `spk_preview_stock_lut`,
`spk_export_di`) are pointwise tables and do not carry the mask.

**`spk_contrast_mask_field(session, tier, &delta, &grid_w, &grid_h)`**
returns the mask as a picture, for a canvas overlay. `delta` is in stops after
the gain bound: positive raises the print's highlights, negative lowers its
shadows. It is sampled at each analysis-grid cell, row-major, `grid_w` ×
`grid_h`, in the frame's own aspect (at least 512 cells on the long edge, 4
per σ).

- It is what the next print of `tier` applies where the nodes print it: on a real frame it was
  bit-identical to the third plane of `SPEKTRALAB_MASK_DUMP`. Since 2026-12-27 the direct print makes
  the same mask from its own table and blurs it on the GPU; `direct_print_variants_checks.py` holds that
  print within 8 codes of 65,535 of the nodes', and the two fields themselves were not compared.
- It needs the tier's cached negative (render the tier first); otherwise it is
  refused.
- With the mask off it returns `SPK_OK`, a NULL field and a 0 × 0 grid.
- It runs the analysis only. It does not draw the print's glare seed, so the
  next print is unchanged: verified byte for byte.
- The floats are engine-owned and valid until the next call on the session.

Research-only environment switches, off the wire:
- `SPEKTRALAB_MASK_DUMP=<file>` writes the analysis grid (`x`, base, δ).
- `SPEKTRALAB_MASK_POINTWISE=1` turns the base into each pixel's own `x`,
  which is RFC-024 §9.1's pointwise comparator.
- `SPEKTRALAB_MASK_GUIDED=1` selects the self-guided base.

## 12. RFC-023 Scene Latitude — wire fields and `spk_scene_latitude` (2026-09-24)

Eight native-only fields, all **shoot layer** and **not live**: the node sits
before the film (after auto-exposure, before `filming.expose.upsample`), so an
edit re-develops the negative (`negative_was_cached` is 0 on the next render).
`parity_schema.py` pins them in `NATIVE_ONLY`.

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `scene_latitude_active` | `camera.scene_latitude.active` | bool | `false` | — | the switch; `false`, or both rooms 0, dispatches nothing (byte-identical to the pre-RFC build) |
| `scene_latitude_norm` | `…scene_latitude.norm` | str | `"power"` | `power` \| `y` \| `max` | the scalar the gain is computed on (RFC-023 §5.2, §15.5) |
| `scene_latitude_highlight_knee` | `…highlight_knee` | float | `2.0` | −24–24 | `K_h`, stops from the metered mid-grey |
| `scene_latitude_highlight_room` | `…highlight_room` | float | `0.0` | 0–24 | `H_h`, stops; **0 turns the highlight side off exactly** |
| `scene_latitude_shadow_knee` | `…shadow_knee` | float | `−2.0` | −24–24 | `K_s` |
| `scene_latitude_shadow_room` | `…shadow_room` | float | `0.0` | 0–24 | `H_s`; 0 turns the shadow side off |
| `scene_latitude_rolloff` | `…rolloff` | float | `2.0` | 1–4 | `m`, the roll-off order |
| `scene_latitude_max_lift` | `…max_lift` | float | `4.0` | 0.25–12 | `L_max`, stops: the smooth bound on the shadow lift |

These are the **resolved** curve, never the UI's pull-backs (RFC-023 §8.3): a
paper change must not re-render an old edit. With both sides on, a delta whose
`shadow_knee ≥ highlight_knee` is refused by `spk_set_params`.

**`spk_scene_latitude(session, request_json, &out_json)`** measures, suggests
and solves; it never renders and never writes a parameter. Request (every key
optional): `highlight_pull_back`, `shadow_pull_back` (stops; 0 = side off;
absent = the suggestion), `rolloff`, `max_lift`, `norm` (absent = the
session's), `margin` (0.25), `shadow_percentile` (0.1 or 1),
`highlight_percentile` (99.9 or 99). Reply:

- `medium` — `shadow_ev`, `highlight_ev`, `latitude_stops`, `y_black`,
  `y_white`, and a 128-point `ramp_ev`/`ramp_y`: a 1024-sample neutral ramp
  rendered through the session's own film, paper and enlarger (grain,
  halation, glare, mask, EDR, crop and **the Decode curve** off), read with
  ISO 6846's criteria. Cached per session until a field it reads changes.
  **Since 2026-10-25 (RFC-035 §5.3)** the probe also runs at Exp. Comp. 0
  wherever the enlarger is not re-timed for it (`print_exposure_compensation`
  false, the product's default): there Exp. Comp. is a pure shift of the
  window (measured −4.6277/+2.3976 at 0, −5.6277/+1.3976 at +1), so the probe
  runs once per film and paper and the reply moves it. Where the enlarger is
  re-timed (the reference's default) Exp. Comp. changes the window's shape
  (−5.1992/+2.3698 at +1), so the probe keeps it. Either way the reported
  boundaries are on the same axis as `scene`, below — before Exp. Comp. — and
  `fit` is solved on them.
- `scene` — `p0_1`, `p1`, `p50`, `p99`, `p99_9` and a 128-bin `histogram` over
  [−16, 16] EV, on the node's own axis: the meter's frame, through
  input_cast/decode/geometry and the session's auto-exposure EV, in the norm.
  The histogram carries `lo_ev`, `hi_ev`, `fractions`, `placed_fractions`
  (present when the fit is valid), and since 2026-10-25 (RFC-035, additive):
  - `fractions_r`, `fractions_g`, `fractions_b` — each channel by itself,
    log2(c / mid-grey) on the same bins and the same `lo_ev`/`hi_ev`, each the
    share of that channel's own positive samples. Before Scene Placement;
    there is no placed form.
  - `exposure_ev` — the session's `exposure_compensation_ev`, c. **Every stop
    in this reply is before Exp. Comp.**: `lo_ev`/`hi_ev`, the percentiles,
    the medium's boundaries and ramp, the fit. Adding c puts one on the film's
    axis, the Decode curve's (§17). There the medium's window is the film and
    paper's own and does not move with Exp. Comp. or the curve, and the
    scene's histogram moves c stops right.
  - since 2026-11-09 (RFC-051, additive): `curved_fractions` and
    `curved_fractions_r`, `_g`, `_b` — the same pixels after the scene
    transform the render applies before the film: the session's committed
    Scene Placement (`node_scene_latitude`), then the Decode curve
    (`node_scene_curve`, §17), each where it is wanted, run on the sample by
    the render's own nodes after the auto-exposure gain. Same bins, same axis
    (before Exp. Comp.), same norm and per-channel rules as `fractions` and
    `fractions_r/g/b`. **Absent** when the session has neither a placement nor
    a curve, and when the request's `norm` is not the session's (a "what if"
    norm would place on that norm, which the render does not). Unlike
    `placed_fractions` they are of the session's params, not the requested
    pull-backs, and they are exact on a colourful pixel: the norm after a
    per-channel curve is not a function of the norm before it, so no host can
    compute them from `fractions`. The scene cache key carries the placement,
    `scene_curve` and Exp. Comp., so a curve edit re-reads the meter's frame.
- `suggested` — RFC-023 §9.3's policy: pull-backs landing each extreme
  `margin` inside the medium, less margin if needed, `valid` false if none works.
- `fit` — `valid`, `issues` (refusals: `pull_back_below_minimum`,
  `pull_back_exceeds_max_lift`, `knees_cross`, `room_below_minimum`,
  `out_of_range`), `warnings` (`knee_past_midgrey`: legal, but the subject is no
  longer in the untouched core), per side `on`, `pull_back`,
  `minimum_pull_back`, `scene_extreme_ev`, `medium_boundary_ev`, `knee`,
  `room`, `landing_ev`, `slope_at_extreme`, and `core_stops`. **`params_delta`
  is present only when `valid`** — it is what a client sends to commit.

The shadow pull-back is the **bounded** lift: `landing_ev` is where the render
really puts the extreme, because the Fit solves the curve for the lift that
`max_lift`'s bound brings back to the pull-back. A pull-back at or beyond
`max_lift` is refused.

## 13. RFC-032/031 overscan and the date back — wire fields (2026-10-01)

**Status: in this engine since 2026-10-02** (`engine/src/pipeline/overscan.cpp`, `shaders/overscan.metal`). The section is the contract every frontend builds against. Checked when it landed: `overscan_checks.py` (34), `parity_schema.py` (the twenty rows are pinned in `NATIVE_ONLY`), `parity_session.py`, and 18 off-path renders byte-identical to the engine before it.

**With the Digital Intermediate** (RFC-028): `film_present` runs before the DI node, so the film's edge and the gate are in the DI, but the scan's view of the holes (`spk_overscan_light`) has no DI counterpart and the perforations do not show. Open.

Twenty-one native-only fields, all **shoot layer** and **not live**. Every mark
(gate shadow, fog, leaks, edge print, DX code, date) is exposure on the
negative, so an edit re-develops it (`negative_was_cached` is 0 on the next
render). The fields sit before `preview_long_edge` with the other native
fields. Design and measurements: RFC-032 §26–§29 and RFC-031 (the date back).

**Overscan: the film outside the frame**

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `overscan_active` | `film_render.overscan.active` | bool | `false` | — | the switch; `false` dispatches nothing (byte-identical to the pre-RFC build) |
| `overscan_format` | `…overscan.format` | str | `"135"` | `135` \| `135_half` \| `120_645` \| `120_6x6` \| `120_6x7` \| `120_6x8` \| `120_6x9` \| `135_xpan` \| `120_6x12` \| `120_6x17` \| `135_sprocket` (§21.4) \| `8_super` \| `16_super` \| `35_4perf` \| `65_5perf` \| `65_15perf` (the cine gauges, §24) | the film and its gate (`135_half`: 18 × 24 mm half frame, below). The panoramic long formats (2026-10-03, reversing "nothing larger than 6×9"): `135_xpan` 24 × 65 on 14 perforations, `120_6x12` 56 × 112, `120_6x17` 56 × 168; their gates are `square` until real strips are measured, and none carries a date. The cine gauges (2026-11-15, §24) print nothing at all on the film: no edge print, frame number, DX, stripes or date |
| `overscan_mode` | `…overscan.mode` | str | `"strip"` | `strip` \| `filed` | the whole film width, or a filed-out carrier's sliver of rebate |
| `overscan_gate` | `…overscan.gate` | str | `"auto"` | `auto` \| `square` \| `rounded` \| `eared` \| `shouldered` \| `kicked` | the gate's shape family (RFC-032 §29.2, §30.2); `auto` lets the camera seed pick one the format's real cameras have. `shouldered` (6×8) also seats the gate at the stock-name edge, with its ears ~1.2 mm from it and the edge print in the recess between them |
| `overscan_holes` | `…overscan.holes` | str | `"white"` | `white` \| `black` | what shows through the perforations (past the film's long edges is `overscan_carrier`'s). `white`: the picture's white (a scan's light). `black`: a black backing or a darkroom print. Either way the cut is not a perfectly vertical knife: a slight rounding of the base shows as a faint, patchy shoulder just outside each hole (1-6 % lift, ~0.03 mm), different on every hole, plus per-hole punch tolerances, roughness and burrs (RFC-032 §30.5, §31.5) |
| `overscan_camera_seed` | `…overscan.camera_seed` | int | `1` | 0–2³¹−1 | **the body**: gate shape and radii, burrs, gate-to-emulsion gap, where the frame sits on the perforations, fog, flare |
| `overscan_frame_seed` | `…overscan.frame_seed` | int | `1` | 0–2³¹−1 | **the advance and the scan**: weave, advance error, scan rotation, leaks, and which numbers are on the edge when `overscan_frame_number` is 0 |
| `overscan_frame_number` | `…overscan.frame_number` | int | `0` | 0–99 | **the frame's number on the edge print** (2026-10-03). `0`: the frame seed's draw, byte for byte. Set: this frame's own mark — the 135 `N`/`NA` pair, the digit by Kodak 120's triangle, Fujifilm 120's number — with its neighbours counting from it and nothing drawn below 1. Kodak 120's counting-edge numbers ("51 / 52") are the roll's, not the frame's, and stay seeded. The last native field, after `antihalation_removed` |
| `overscan_carrier` | `…overscan.carrier` | str | `"none"` | `none` \| `black` \| `open` | **what a strip scan shows past the film's long edges.** `none` (the default since 1.3.1): nothing — the canvas ends at the film's edges, and where the scan's tilt carries a corner past the edge the film is drawn on, so there is no band and no wedge. `black` / `open` (2026-10-03): the canvas reaches 0.40 mm past each edge and shows a carrier, or the scan's light. Nothing on the film changes with it. `filed` never reaches the edge |
| `overscan_pair` | `…overscan.pair` | bool | `false` | — | **a half-frame pair on one strip** (2026-10-03). `135_half` only (another format is refused), held level or turned. The input carries both pictures at the gate's height: the first 18 mm wide, the second starting **19.00 mm** (one advance of 4 perforations) along, so the frame is 37 × 24. The gate is exposed twice; the gap between is unexposed film; the edge print, fog, leaks and halation run across both as on one piece of film |
| `overscan_fog` | `…overscan.fog` | float | `1.0` | 0–4 | edge fog's strength; 0 = none (see *Edge light* below) |
| `overscan_leaks` | `…overscan.leaks` | float | `0.0` | 0–4 | spool light leaks: their count and strength; 0 = none (see *Edge light* below) |
| `overscan_edge_text` | `…overscan.edge_text` | str | `""` | — | the stock's edge print. **The host chooses** real names or display names of its own. On Fujifilm's 120 layout the first of several words is the maker's mark, printed apart from the name |
| `overscan_f_number` | `…overscan.f_number` | float | `0.0` | 0–64 | from EXIF; sets the gate's penumbra. 0 = unknown (f/5.6) |

**The date back: one mechanism, three faces**

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `date_imprint_active` | `film_render.date_imprint.active` | bool | `false` | — | the switch; works with overscan off (in the frame) or on |
| `date_imprint_style` | `…date_imprint.style` | str | `"lcd"` | `lcd` \| `dots` \| `data` | seven segments, slanted; an upright 5×7 dot matrix; shooting data in a 5×7 face |
| `date_imprint_text` | `…date_imprint.text` | str | `""` | — | **formatted by the host**: `'26 10 1`, or `Av 1/125 F2.8 +1.0Ev 45mm SPOT ISO 200` for `data`. The 5×7 face draws 0–9, A–Z, m v s and `. / - + : ' ( )`; anything else is a space |
| `date_imprint_text_b` | `…date_imprint.text_b` | str | `""` | — | a pair's second frame's date, placed in its own gate with the same face, corner and insets. Empty: none on it. Ignored without `overscan_pair` |
| `date_imprint_data_text` | `…date_imprint.data_text` | str | `""` | — | **the shooting data, printed as well as the date** (1.3.1), **formatted by the host** like `date_imprint_text` under `data`. Between frames on 135, in the margin on 120; needs the film edge. Empty: none. Ignored under `style` = `data`, where `date_imprint_text` is the data line. Native-only, after `date_imprint_text_b` |
| `date_imprint_placement` | `…date_imprint.placement` | str | `"frame"` | `frame` \| `rebate` | `lcd`/`dots`: in the picture, or between frames (needs overscan) |
| `date_imprint_corner` | `…date_imprint.corner` | str | `"br"` | `br` \| `bl` \| `tr` \| `tl` | frame placement, in the **film's** frame (the camera held level), never the picture's: on a turned full frame the date turns with the camera (below) |
| `date_imprint_inset_x` | `…date_imprint.inset_x` | float | `3.0` | 0–30 | mm from the gate's side to the text |
| `date_imprint_inset_y` | `…date_imprint.inset_y` | float | `2.4` | 0–30 | mm from the gate's top/bottom to the text |
| `date_imprint_size` | `…date_imprint.size` | float | `1.0` | 0.4–3 | a scale on the face's own height (lcd 1.3 mm, dots 0.95 mm, data 0.50 mm on 135 / 0.55 mm on 645) |
| `date_imprint_ev` | `…date_imprint.exposure_ev` | float | `3.5` | −2–8 | the LED's exposure, stops over 18 % grey |

**Edge light: fog, spool leaks and gate flare (the random light)**

All three are light added to the raw exposure before halation. They develop,
halate and grain like the picture.
Two settings drive them; the rest is drawn from the seeds. Measurements and
reasoning: RFC-032 §25, §27.

| effect | what it is | amount | shape | drawn from |
|---|---|---|---|---|
| **Edge fog** | the spool's light piping into the film's edges (135: the cassette lips; 120: the backing paper's edges) | at the edge: `overscan_fog` × 18 % grey × 2^(0.3 ± 0.4) stops | decays inward from the nearer long edge, `exp(−d / w)`, w = 0.8–1.8 mm (135) or 1.2–2.6 mm (120); along the film it swells and fades as 0.3 + 0.7 × two-octave noise with a 5–11 mm period | strength, width and period: **camera**; where the swells fall: **frame** |
| **Spool leaks** | brighter blobs at the edge where light got past the spool, as in the owner's IMG_6473 | count = round(1 + 2 × `overscan_leaks`), at most 6 (`leaks` = 0: none; 1: three), times canvas length / 90 mm on a canvas longer than that (6×12 ×1.3, 6×17 ×1.9; at most 12); each `overscan_leaks` × 18 % grey × 2^(0.5–2.5) stops | Gaussian along the film (σ 1.2–4 mm), decaying inward from its edge (0.4–1.3 mm); on 120 (2.5 mm of rebate) a strong one reaches into the picture | which edge the body leaks from (50/50 per body): **camera**; each leak's position anywhere along the canvas, edge (80 % the body's side), strength and size: **frame** |
| **Gate flare** | the gate's bevel reflecting the scene onto the film just outside the frame: a thin rim that is bright where the picture is bright | 0.10–0.35 × the scene's own light just inside the gate | decays outward from the gate's edge over 0.03–0.08 mm, following the gate's shape | **camera** (no setting) |

- **Colour.** Fog and leaks share one light: a 2800 K source from the front,
  weighted through *this film's* own spectral sensitivity, so the colour
  follows the stock with no per-stock table. Gate flare has the scene's
  colour.
- **Same seeds, same light**, as with the rest of the overscan. A new frame
  seed moves the leaks and the fog's swells but keeps the body's character:
  its leaky side, fog strength and width.
- **Fog only shows where it reaches mid-grey.** A print stays black until the
  negative has mid-grey-like exposure, which is why the edge level sits at
  ~+0.3 stops (measured by sweeping it, RFC-032 §27). Halving
  `overscan_fog` takes a full stop off the edge level.
- **Off means off.** `overscan_fog = 0` zeroes the fog's amplitude and
  `overscan_leaks = 0` draws no leaks, so neither adds any exposure. Gate
  flare stays: it is part of the gate.

**The date back: how a date is printed, and where**

- **What it is:** a light inside the camera's back, behind the film, shining
  through a mask. The engine draws the mask (seven segments for `lcd`, a 5×7
  dot matrix for `dots` and `data`) and adds it as exposure on the negative
  before halation. So it develops, halates and grains with the picture, and
  prints from behind the film (no blue layer, which is why it is
  orange-red).
- **Strength and softness:** the light is `date_imprint_ev` stops over
  18 % grey, through RFC-031's 2700 K LED and orange light guide. The mask
  is softened by 0.015 mm (the projection's blur).
- **It belongs to the camera, not the picture.** Every placement is in the
  film's own frame: along the film, across it, with "down" the camera's
  down when held level. `date_imprint_corner` (`br` default) and
  `date_imprint_inset_x/_y` name a corner and its insets *in that frame*.
- **When the camera is turned:**

| how it was shot | picture | where `br` lands | how it reads |
|---|---|---|---|
| full frame held level | landscape | lower right | upright, along the film |
| full frame turned (portrait) | portrait, film runs down the picture | lower left, beside the picture | rotated a quarter turn, running down the film; never upright |
| half frame held level | portrait, film runs across it | lower right | upright |
| half frame turned | landscape, film runs down the picture | along the film | rotated |

  An upright date in the corner of a portrait full frame is impossible on
  film, and the engine does not draw one.
- **The date alone (overscan off)** draws on the bare frame. The film's
  direction comes from the frame's shape and `overscan_format`: a `135`
  frame taller than wide, or a `135_half` frame wider than tall, was shot
  turned. Set `film_format_mm` to the format's long edge (36, or 24 for half
  frame).
- **The quarter turn:** for a turned camera it is always the same one, the
  one the overscan layout uses (the stock name reads down the picture's
  right edge).

**135 half frame (`135_half`)**

- **The frame:** 18 × 24 mm, advancing 4 perforations (19.00 mm) a frame
  instead of 8 (38.00 mm). 72 frames on a 36-exposure roll, ~1 mm between
  frames.
- **Held level** the frame is portrait, 18 along the film by 24 across it.
  Turned, it is landscape.
- **Same film:** 35 mm wide, KS perforations, the same DX code and edge
  print. The film marks every 19 mm (`12`, `12A`, …), and the DX code
  repeats there with its half-frame bit. That is two per full frame, so a
  whole code survives the lab's cut between frames, and on half frame it
  means one per frame. Each half frame carries one number and about half
  the edge print, so on a half-frame strip the stock name or a number
  shows, not both.
- **Overscan:** the canvas is the film's width across and the frame plus
  ~0.45 mm a side along (the 1 mm gap). The frame's pixel pitch is set from
  its 24 mm long edge.
- **Date faces:** `lcd` and `dots` as for 135, placed by the rules above.
  `data` between frames uses the 1 mm gap, so keep its `date_imprint_size`
  at or under 1.

**Rules a host relies on**

- **The output grows.** With overscan on, `spk_result.width/height` are the
  film canvas, not the source: e.g. a 2400×1600 135 frame renders at
  about 2514×2333 (the exact size follows the gate and the camera seed).
  Never assume the source size.
- **The frame's pixel pitch is the format's.** Overscan sets the frame's long
  edge to the format's gate (36.25 × 24.3 for 135 — the mean of seven real strips, 2026-10-03 —
  24 for half frame, 56, 69.5, 76 or 84 mm) and overrides
  `film_format_mm`, so grain and halation are at the format's scale. Picture
  aspect is the host's crop. The engine reads the film's direction from it
  (a landscape 645 or a portrait 6×7 runs vertically).
- **A strip scan ends at the film's long edges** (1.3.1, 2026-10-04: the
  owner did not want the 0.40 mm of pure black a carrier put past them, and
  did not know why it was there). `overscan_carrier` = `black` or `open`
  brings the 0.40 mm back. Either way nothing printed on the film is cut at
  any length or tilt and no sliver of the holes' light shows (before
  2026-10-03 the canvas cropped ~0.14 mm inside the film, which did both):
  with no carrier the film is drawn on under the corners a tilted scan
  carries past its edge. The scan's tilt is capped by how far it moves the
  film's ends, 0.27 mm: 0.35° up to 6×9, 0.27° on 6×12, 0.18° on 6×17.
  The canvas size depends on the source size and the frame spacing. Spacing
  is the camera seed's (0.75–0.95 mm on 135). On 120 it also moves
  ±0.25 mm with the frame seed. A host reads the size from every result.
- **Seeds are the host's to keep.** `camera_seed` per body or per user;
  `frame_seed` per photo, stored with the edit. The same seeds always give
  the same film. A new frame seed never moves the body's draws (gate,
  perforation phase, fog). A new camera seed re-draws the frame's too,
  because the frame stream is keyed on both.
- **Where the back prints** (1.3.1, 2026-10-05). It prints two things, each
  in its own place, and both at once when both are sent: the **date**
  (`date_imprint_text` under `style` = `lcd` | `dots`) and the **shooting
  data** (`date_imprint_data_text`; or `date_imprint_text` under `style` =
  `data`, which prints the data alone as before). On 135 and 135 half frame
  the date is in the picture (or between frames with `placement` = `rebate`)
  and the data between frames, rotated; when both go between frames the data
  takes the gap before the frame and the date the one after. On 120 — 645,
  6×6, 6×7, 6×8, 6×9 — both are one line in the film margin beside the
  frame, the data from the frame's leading end and the date ending at its far
  end; a 120 date needs the film (`overscan_active`), there being no margin
  without it. On the panoramic formats nothing is drawn. Until 1.3.1 the
  three faces were one choice, so a frame carried its date or its data and
  never both, and no 120 format but 645 printed anything (data only).
- **Every stock's own film edge** (2026-10-03, from the owner's scans in
  `reference_film/`, which stay untracked): a per-stock look table
  (`kEdgeLooks`, `overscan.cpp`) keyed like the DX table. Kodak negatives:
  the measured Kodak layout (12.7 mm DX, caps 1.22 top / 1.40 bottom,
  numerals widened ×1.25 and tracked apart, tan). Fujifilm slides (Provia,
  Velvia): no DX bars, orange matrix faces, bold numbers on both
  edges, "36 ▷ 27A". X-Tra 400: 14.1 mm DX reading 628, condensed numbers,
  "S-400". Pro 400H (120): one edge, the maker's mark/roll number, frame
  number, a stepped tack marker, "PRO400H", "EFCDCD". **The maker's mark on
  Fujifilm 120 is the host's** (2026-10-04): the first word of `edge_text`
  when it has more than one ("FUJI PRO400H" prints "FUJI" before the even
  numbers and "PRO400H" as the name); a single
  word prints no mark. The engine draws no maker's name of its own. C200: Kodak's layout in a
  regular weight (it is Kodak-made: DX part 1 = Gold's). Vision3: one
  "EASTMAN 52xx" keycode line and dashes, no numbers or bars. E100: white
  marks. On Kodak 120 the name is centred between consecutive numbers.
  **The black-and-white stocks** (2026-10-09; the profiles are the product's and not installed,
  §15): one emulsion, so the printer's light is the same in all three layers and the marks are
  grey. Tri-X 400 and T-Max 100: Kodak's layout with no DX bars (none on the strips), Tri-X in the
  regular weight. Neopan 100 Acros II: the Fujifilm slides' layout (dots, no bars); a text's "II"
  standing as a word is one cell, so the host sends "FUJI 100 ACROS II". HP5 Plus 400: Ilford's
  135 print is Kodak's two bands turned half a turn -- with the picture upright the DX code
  (13.06 mm, reading 1753 = 109/9) and the frame numbers run along the top band and the name reads
  upside down along the bottom one, in a square 5 × 7 face with 1.50 mm caps ("ILFORD HP5 PLUS").
  Its frame numbers' face and order are assumed (the one strip is cropped through them), and its
  120 edge borrows Kodak's.
  **CineStill 800T** (2026-10-23, from the owner's screenshots: three 135 frames on two rolls,
  four 120 6×7 frames on two rolls): yellow-orange ink, no DX bars. On 135 the host's text alone
  runs along one band in the square 5 × 7 face (caps 1.47 mm, a character every 1.38 mm, once a
  frame, starting 6.4 mm before the frame's number); the other band carries "N" in a heavy
  monospaced face standing on the film's edge (caps 1.78 mm, 0.79 mm past a perforation's centre)
  and 18.4 mm on a stepped arrow and "NA" (caps 1.09 mm). On 120 the count runs above the frame
  ("18" and a 3.4 mm wedge pointing back at it, every 39.5 mm) and below it a batch number and
  the host's name (caps 1.23 mm, 25.0 mm apart, 66.6 mm a period); the batch is 4789 or 4727, the
  only two the frames show. No wire change: the stock id selects it and `edge_text` carries the
  name ("CINESTILL 800T").
  **The lettering, re-measured 2026-10-04** (the owner's real-against-rendered
  pairs; 1.3.1). Fujifilm's print is a dot matrix and is drawn as one: every
  mark is a pattern of dots 0.1155 mm apart along the film and 0.0984 mm
  across it, each dot a disc 0.114 mm across, so strokes stay beaded. Its
  faces were read off the strips dot by dot: names 7 × 9 with one-dot strokes
  (a character every nine dots), frame numbers 12 × 16 with three-dot stems,
  the half frame's "36A" 8 × 12 with two-dot strokes, the roll length 3 × 5,
  and the arrow itself 22 × 12 dots. A text's closing "III" is the film's
  one-cell numeral, so the host still sends "FUJI RDPIII". Fujifilm 120 is a
  plain 5 × 7 matrix of larger dots (0.161 × 0.148 mm apart, 0.15 across, zeros slashed, RDP's III three plain strokes,
  caps 1.05 mm) with its marker in the same dots; the code after the name
  ("EFCDCD") is 5 × 7 on the 135 grid. X-Tra 400's numbers are the two-dot
  face, not a condensed Helvetica; its bars and arrow are still drawn solid.
  Kodak 120: the first word and the numbers are an extended black face
  (Helvetica Neue Bold ×1.3 along the line, "KODAK" 7.3 mm at caps 1.13), the
  rest of the name follows 2.5 mm on in an ordinary bold (Medium on Portra) —
  a gap, not a word space.
  **No print** (2026-12-21, 2.5.0): a stock outside the edge table (`kEdgeLooks`), and the
  Fujifilm colour negatives listed at its end, draws no maker's print -- no name, numbers, arrows
  or bars on any gauge -- and the host sends an empty `edge_text`. The film edge itself, the
  date back and (those Fujifilm negatives, on 135) the stripes are drawn as ever. No wire change.
  **Borrowed, no reference:** Pro 400H on 135 (X-Tra's layout), Velvia 100
  (Velvia 50's), E100 on 135 (Kodak's), every half-frame layout. The host's
  `edge_text` is the film's own words, with the emulsion suffix where a strip
  shows one ("KODAK GB 200-7", "KODAK PORTRA 800-3").
- **A perforation's edge is a scan's** (2026-10-04, measured on the eight
  135 strips in `reference_film/`): it takes 44-71 microns (median 59) to go
  from 10 % to 90 % of the hole's light, so the edge is a Gaussian of sigma
  17 microns in film millimetres plus the pixel's own width -- about 55
  microns at 25 px/mm and 43 at any larger size, where it used to be one
  pixel (5 microns on a 6000 px frame). The scan's view of the holes is
  composed after the scanner's blur and sharpening, which had drawn two
  pixels of pure black around every hole; on the strips the film just outside
  a hole is 0.5-1.0 of the film nearby. All four sides of a hole are alike
  (the leading edge had been cut hard, with no shoulder). The film's long
  edges against the carrier are unchanged.
- **DX code** (135): ISO 1007, 12.7 mm on Kodak (measured 12.64–12.78),
  14.1 mm on X-Tra 400, drawn from the stock's DX number — read off the
  strips where one could be (Gold 200 = 1548, Portra 160 = 1534, C200 =
  1550, X-Tra = 628), the database's otherwise (Portra 400 = 1277, …).
  Stocks with no DX code (Vision3, Kodachrome, the Fujifilm slides) print
  no bars. The bars are the same for every host; only `edge_text`
  differs.
- **Refusals:** an unknown enum value is refused by name with the valid list.
  Overscan on the striped executor (`striped = true`) is refused. A host
  must render whole-frame when overscan is on. **The frame is the gate:** a
  frame whose shape is not the format's gate (either way up, within 5 %) is
  refused — `a 1800 x 600 frame is not the 135 gate's shape (36 x 24); crop
  the picture to the gate first` — because it was laid out as if it were and
  the picture was cut by the film's width (2026-10-03). The host crops first.
- **Marks stay in their place:** an edge text longer than its slot between
  the frame numbers is cut back to the words that fit, and a date too large
  or too far inset for the frame is kept inside it (2026-10-03).
- **Tests:** `engine/tests/overscan_checks.py`. They include a DX
  code read back off the rendered pixels; white hole interiors; edges that
  differ from hole to hole; black holes that still read as holes; the date
  turning with the camera; the half-frame canvas; a reprint of a film
  canvas, on the live tier after the full one has rendered and after a
  print-layer edit has rebuilt the pipeline, equal to a fresh render pixel
  for pixel; the marks' limits; the gate's shape; the frame number (0 is the
  seed's draw, a number set changes the edge, two numbers differ) on three
  layouts. 63 checks.

**A pair's two frames, each its own** (2026-10-04):

- **The date with no film edge.** `overscan_pair = true` with `overscan_active = false` and the date on: the frame is the piece (both pictures along its long edge, either way up), and each frame gets its own date in its own corner -- `date_imprint_text` on the first, `date_imprint_text_b` on the second (empty: none). `overscan_format` must be `135_half`.
- **Scene Placement per frame.** `scene_latitude_split` (float 0–1, default 0 = one curve for the frame) is where the second frame starts along the frame's long edge, as a fraction of it; from there the node uses `scene_latitude_b_active`, `scene_latitude_b_highlight_knee`, `_b_highlight_room`, `_b_shadow_knee`, `_b_shadow_room` instead of the first set. Roll-off, the lift bound and the norm are shared. All six are native-only SHOOT fields.
- **The Fit on one frame.** `spk_scene_latitude`'s request takes `region`: `[x0, y0, x1, y1]`, normalised to the frame the engine was handed. The scene is then measured inside it only; the reply's `params_delta` still names the first set, and the host maps it onto the frame it asked about.
- A turned pair (the film running down the picture) renders: the first frame is the upper one.

**`spk_overscan_geometry(session, char** out_json)`** (2026-10-03) returns where
the gates are on the canvas the session's last render laid out: `valid`,
`canvas_w`, `canvas_h`, `mm_per_px`, `vertical`, `format`, `gate_mm`,
`penumbra_mm` and `gates` -- one quad per gate (two for a pair), eight numbers
each: the corners normalised to the canvas (so they hold at every tier), in
the film's order (s0,t0), (s1,t0), (s1,t1), (s0,t1). `{"valid": false}` with
overscan off or before a render. It never renders. A host uses it to keep a
crop overlay, a meter or a per-gate print cut on the picture and off the
rebate. The quad is the gate's nominal rectangle; the gate's own corners, ears
and penumbra are inside a few tenths of a millimetre of it.

**Proposed, not implemented** (for the frontend contract):

1. A per-gate Scene Placement for a pair (the half-frame pair's E3).
2. A per-render diagnostic when a date is asked for but not drawn (wrong
   format or style), so the UI can grey the control instead of failing
   silently.
3. `overscan_holes` acts only in the print stages and could become
   `print`-layer (a reprint, not a re-develop). It stays `shoot` until a
   reprint is shown to keep the overscan layout across a pipeline rebuild.

## 14. `filter_shift_scale` — what a unit of the two filter shifts is (2026-10-04)

`y_filter_shift` and `m_filter_shift` are the oracle's fields and keep its range, −1…1. The engine adds them to the enlarger's filter pack, which is in CC units (the solved neutral is about 55 / 65), so sent bare the whole range is **one CC**: measured at the ends on `_smoke_1mp.tif`, blue against red moves 0.014 stop and green against magenta 0.009 — nothing a person can see. The Enlarger's two filters shipped that way.

| field | type | layer | default | range | live |
|---|---|---|---|---|---|
| `filter_shift_scale` | float | print | 1.0 | 1–60 | yes |

The pack is `neutral + shift × filter_shift_scale` for M and Y (C has no shift). Native-only: at the default a request renders exactly as the reference does, and `parity_render`'s `filter_shift` case (which does not name it) still passes. The Digital Intermediate's live offsets (`di_live_offsets`) carry the same factor. The preflash's own shifts are not scaled.

The macOS app sends **40** always (`FilmParams.filterShiftCC`), so its sliders' ends are ±40 CC: blue against red ±0.3 stop of the print's encoded values on the fixture, pinned by `EnlargerFilterTests` (red at a scale of 1). More filtration prints the *other* way on a negative — Yellow up is a bluer print, Magenta up a greener one — and the app's slider tracks are coloured as the print goes.

It is live for the same reason the shifts are: it changes the light on the paper and nothing upstream.

## 15. `camera_filter` — a colour filter on the lens (2026-10-07, branch `bw-tri-x`)

Native only; the Python reference has no such stage. String, SHOOT layer (an edit re-develops),
default `""` (none). Names: `w8` `w11` `w12` `w15` `w21` `w25` `w47` `w58` (Kodak Wratten numbers);
any other value is refused with the list.

- The filter's transmittance (`engine/src/core/camera_filters.hpp`, 380-780 nm at 5 nm) multiplies
  the film's spectral sensitivity before the upsampling table is built (`film_sensitivity`,
  `hanatos.cpp`). The setup cache keys on the resulting sensitivity, so nothing else changes.
- **The filter factor is given.** One scalar, the green-sensitive layer's ratio under the film's
  reference illuminant, divides the result: on a one-emulsion film 18 % grey keeps its exposure, and
  a colour film keeps the filter's cast. Auto exposure meters the input and never sees the filter.
- **Only the picture passes the lens.** Overscan's edge print, fog and date back read
  `film_sensitivity_edge_`, the sensitivity without the filter.
- Data: Kodak B-3 tables as transcribed (third-hand). Against Tri-X 400's published factors the
  computed ones are within 0.21 stop for six of seven filters in daylight; No. 58 is 0.67 stop high.
- Measured (`research/bw-tri-x/engine-test/test_filter.py`): the wire field agrees with a profile
  whose sensitivity has the same table baked in to 2/255; a live session re-develops and returns;
  the 135 and 645 rebates change by at most 1/255 under `w25`.
- Not verified: colour stocks beyond one render; the app has no control for it.

## 16. CineStill 800T — the back-reflection halo and `halation_headroom_ev` (2026-10-23, branch `cinestill-800t`)

**`film_stock: "cinestill_800t"`** is a product profile (`engine/resources_product/profiles/`) and
an **alias**: `"derived_from": "kodak_vision3_500t"` with only `info` keys of its own (`name`,
`use: still`, `antihalation: no`). The engine loads the base's data whole and lays the alias's
`info` over it (`load_profile`); the neutral print pack falls back to the base's row. The film's
stock in replies and in the setup cache is `cinestill_800t`.

**A film with no anti-halation layer** — a profile whose own `antihalation` tag is `no`
(`cinestill_800t`), **or any film under `antihalation_removed`** — takes the **back-reflection**
halo instead of the reference's three Gaussian bounces, and answers `halation_headroom_ev` (the
owner's decision for 2.0, 2026-10-23). Vision3 500T with its layer switched off renders exactly as
CineStill 800T. Every film switched off takes CineStill's base geometry and per-layer strengths,
the only stock they were measured on. **1.3.x differs:** on `release-1.3.4` the switch keeps the
reference's Gaussian `no` preset (0.30 / 0.10 / 0.015) and ignores the headroom. The base's
rear face reflects the light the emulsion scatters into it (Fresnel inside the critical angle, all
of it past 42.5°), and inside it the camera's pressure plate returns 10 % of what leaves the base,
so a point light exposes a disc with a brighter rim at r_c = 2 d tan θc = 1.83 d, then a cos⁴
tail; the emulsion's re-scatter (35 %) sums further bounces. **Per layer**, the light returning to
green and blue crosses the layers below them at the slant θ and loses exp(−τ(1/cos θ − 1)),
τ = 0 / 1.2 / 3.0, so red's halo reaches furthest (90 % of its energy within 8.2 d, green's 3.8 d,
blue's 2.7 d). `engine/tests/halation_psf_fit.py` integrates it and fits a four-Gaussian kernel
per layer in `engine/src/core/halation_psf.hpp`; d = 120 µm, which is what a CineStill scan
measures (the flat orange band beside a tube light ends at 0.21 mm). Strengths R/G/B
0.30 / 0.03 / 0.003. Checked against the scans' red/green half-height reach, 1.49–2.65 on five
lights (measured by a GPT Astra study, 2026-10-23): a +9 / +12 EV disc renders 1.92 / 2.12;
a kernel shared by the three layers swings out of that range with brightness
(`cinestill_checks.py`).
`halation_amount` stays an area multiplier (d scales with its square root). Films with a layer are
unchanged byte for byte. **The Python reference's `no` preset is the Gaussian one; there is no
parity case for it.**

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `halation_headroom_ev` | `film_render.halation.headroom_ev` | float | `4.0` | 0–8 | **back-reflection only.** The stops a *clipped* highlight is taken to have been above what the frame recorded. The negative's exposure has each pixel scaled by 2^(headroom · s), s the product of two smoothsteps of the pixel's brightest channel: within a stop of the frame's own maximum (full from a quarter stop under it), and +1.5 … +2.5 EV over mid-grey. A lamp clipped at +3.5 EV exposes the film as a +7.5 EV lamp would — its halo, and its core on the film's shoulder (a clipped red tube's core prints pink-white inside a red halo); a face auto-exposure lifted to +2.5 EV on a night frame, three stops under the lamps, is left alone. `0` is the recorded frame. Native-only, SHOOT, not live, after `camera_filter` |

`node_headroom` runs in the whole-frame `film_boost` stage, after `boost` (the frame's maximum is
its statistic) and **before `film_overscan`**: the edge print, fog and date are exposures the engine
knows exactly, and halate at what they are. Measured canvas against export (live 1200 px vs full
downscaled): the halo's energy is 0.83–1.01 of the export's (the low end a frame of tiny lights), and the frame's mean difference is no
larger than plain 500T's. The kernel `spk_highlight_headroom` is Metal only: the Vulkan backend
refuses a back-reflection film at dispatch.

## 17. `scene_curve` — the Decode curve, a tone curve on the scene before the film (2026-10-24, branch `mac/decode`; axis after Exp. Comp. since 2026-10-25, RFC-035)

Native only; the Python reference has no such stage. String, SHOOT layer (an edit re-develops), not
live, default `""` (off: the node is not dispatched, and the render is the one without the field, to
the bit). Declared after `halation_headroom_ev`.

The owner (2026-10-24) asked for a curve "that works similarly as the current curve in edit … but it
applies straight to the linear tiff", in place of Scene Placement. The host draws it with its Edit
curve's own data and sends it as a table:

- **The value**: `5n` comma-separated numbers in 0…1, n ≥ 2 — five rows of `n` samples in the order
  rgb, luma, r, g, b, each row the curve at `i/(n−1)`. The Mac app sends n = 129. Anything else
  is refused with the field named (`parse_scene_curve`, `params.cpp`).
- **The axis is stops about mid-grey on the film** — the metered scene *as exposed onto the film*, after
  Exp. Comp. (RFC-035 §5.3, 2026-10-25; before that it was the scene before Exp. Comp.): the unit
  square's 0…1 is −8…+8 stops (`kSceneCurveStops`) on both axes, so the film's mid-grey is the centre
  and the diagonal is no change. A point at +1 is what lands one stop over mid-grey on this film,
  whatever Exp. Comp. put it there. A host draws `spk_scene_latitude`'s histogram and window on it by
  adding `scene.histogram.exposure_ev` (§12). A table sent before the change renders the same at Exp.
  Comp. 0 and moves by c stops otherwise (no version flag: the owner had no frames to keep).
- **Where**: `node_scene_curve` (`scene_latitude.cpp`, kernel `spk_scene_curve` in
  `scene_latitude.metal`), after `node_scene_latitude` and before `node_upsample` — after the meter and
  before Exp. Comp. (`node_exposure`). It is pointwise, so it bands with that stage.
- **What**: a gain on the linear signal, never a re-encoding. For a value v, E = log2(v / mid-grey)
  and c = `exposure_compensation_ev`; the row is read at E + c and v is scaled by 2^(f(E + c) − (E + c)).
  `node_exposure` then multiplies by 2^c, so the film's exposure is exactly f(E + c): the curve applied
  after Exp. Comp. without moving the node across `node_upsample` (a per-channel gain does not commute
  with the spectral upsample, so the reorder would change the picture). c reaches the kernel as `p[6]`. Luma first, as one gain on Y (the meter's
  row) for all three channels; then the rgb row on each channel; then each channel's own row — the
  order of the app's Layer 2 curve. Past ±8 stops the end's gain holds (slope 1), so the curve never
  folds a value back. A value that is not positive and finite passes as it came.
- Not under `debug.lut_mode` (the print LUT bake stands for the paper).

| field | path | type | default | meaning |
|---|---|---|---|---|
| `scene_curve` | `camera.scene_curve` | str | `""` | the Decode curve's five-row table, above. Native-only, SHOOT, not live |

Checked (`engine/tests/scene_curve_checks.py`, needs only `build.sh dylib`): `""` equals no field,
bit for bit; an identity table is no change; an rgb or luma row lifted by one stop renders exactly as
the input doubled, and a red row as the red input doubled; past +8 stops the end's gain holds; three
malformed tables are refused. Since RFC-035: under Exp. Comp. +1 a local bump at film stop 0 renders
exactly as the same bump at Exp. Comp. 0 on the doubled input (red on the pre-change kernel, 0.114);
the window plus `exposure_ev` is the same at Exp. Comp. 0 and +1, with and without a curve; a neutral
frame's `fractions_r/g/b` equal its `fractions`, and doubling red moves only `fractions_r`, four bins. The Vulkan backend has no `spk_scene_curve`.

RFC-051 (2026-11-09): `spk_scene_latitude` measures the frame after this node as well (§12,
`curved_fractions`). Checked in the same file: absent with no curve and no placement; equal to
`fractions` under the identity table; an rgb +1 stop row is `fractions` four bins up, each channel's row
too, and at Exp. Comp. +1 as well; a committed placement alone is present and brings the top end down; and
on a tinted ramp under a local squash the curved CDF equals the CDF of the frame transformed in numpy and
measured with no curve (|d| 0.000), where a bin-push of `fractions` misses by 0.040.

## 18. v2 Mac minilab and lossless execution caches (2026-10-24)

The 100-field wire, ABI and `scene_curve` format are unchanged. For each qualified
film/paper pair, the Mac engine automatically uses the v2
minilab print transform: negative CMY → recovered log-positive RGB → 65³
trilinear paper CMY → the existing scan/output stages. The bundle's
`minilab/index.json` identifies qualified pairs and the exact profiles/tables.
The sRGB output selects its sRGB calibration; other supported outputs select
the ProPhoto calibration and retain their own downstream output transform.
Unlisted pairs retain optical printing; DI, scan-film, positive and monochrome
paths retain their existing meanings. Corrupt/missing listed calibration is an
error, never an implicit optical substitution.

For minilab-qualified rendering, the research transform replaces the optical
enlarger/exposure/print-curve block. Its enlarger controls (including
`print_exposure`, filter shifts, preflash, print gamma and contrast mask) remain
accepted wire fields but do not alter that calibrated block. Film exposure,
Decode and film effects still operate upstream; scan/output controls still
operate downstream. The optical paths retain the earlier control semantics.
The dedicated DI/stock-LUT export APIs still return their own documented
transforms, not a minilab approximation.

**Negative hue correction (2.5.1).** The optional boolean `negative_hue_correction`
maps to `io.negative_hue_correction` and defaults to `true` when opening a
session. It is a non-live print field. Changing it rebuilds print setup and
reprints the cached negative. On an optical colour negative to colour paper
print, `false` skips the hue refinement and retains the optical print.
`true` keeps the previous behaviour, including the optical result where the
refinement is unavailable. A calibrated minilab pair, a scanned film, a
positive, monochrome stock or a Digital Intermediate ignores the setting.
The optical reference mode and `SPK_NEGATIVE_HUE=0` still suppress the
refinement. This field never changes film exposure or measured profiles.

Factory edge lettering is a separate exposure with fixed 2% factory back-return
and unit effect multipliers. Camera scene spill and date exposure retain the
camera path. This changes the v1 optical edge model to the approved v2 model;
performance validation compares against that same v2 model.

Execution may reuse a private lossless float32 pre-grain disk checkpoint. There
is at most one slot per process (1 GiB including its header), no retained GPU
checkpoint and no checkpoint write on the first render. A grain-only edit may
probe admission; actual write/read cost must repay the skipped work. Source
session identity, tier, dimensions, all fields except the downstream
grain controls, and stage version identify the slot. Every non-grain edit
invalidates it conservatively, including `scene_curve`, stock reloads and
halation's zero crossing. Session teardown closes the slot; any I/O failure
falls back to full computation. Striped rendering does not use it.
**Grain softness.** `grain_softness_um` (`film_render.grain.softness_um`) is a
SHOOT float in 0–16 µm, default 0, applied on the next render. It runs after the
pre-grain checkpoint. When its requested sigma in film pixels exceeds the
stock's existing grain blur, only the grain deviation takes the larger sigma.
The clean density retains the existing blur. Zero preserves the original grain
path, and disabled or zero-amount grain bypasses softening.

`SPK_CHECKPOINT_MODE=off` is a diagnostic forced-full path, not a new wire field.
`SPK_V2_REFERENCE_OPTICAL=1` is exclusively the old-oracle qualification switch.

## 19. HDR: a slide's HDR scan (`scan_hdr_*`, `grain_seed`) and the session's gain curve (`spk_session_hdr_curve`) (2026-11-06, branch `mac/hdr-protection-research`)

`PRD/HDR-PORT-PLAN-2026-11-06.md` D1, D2 (plumbing) and D4: the engine half of Enable HDR.
Four wire fields (the wire is 104 fields now; §18's "100-field wire" was the count then) and one
entry point. Every default is a bypass, and the entry point never renders: a session that sends
none of this renders today's picture to the bit (`engine/tests/hdr_bypass_checks.py`, against the
engine before the change; `parity_render.py`'s 23 picture hashes unchanged).

### 19.1 A slide's HDR scan — wire fields

A positive film scanned (`scan_film`) only; anything else ignores the fields. `core/scan_hdr.{hpp,cpp}`:
each dye layer's curve moved above its own knee (family A, κ 0.8, one
stop), three lifts solved on the host so the clear base scans to k × its own XYZ (untinted), the HDR
density squeezed into the film's own range for the develop (grain reads a density below the base as
the base) and expanded again by `spk_scan_hdr_expand` (Metal) before today's `spk_spectral_epilogue`.
Those are the nodes. Since 2026-12-27 a slide's HDR scan takes the direct print, as a plain slide has since
2026-12-23, with the same expansion inside its pass (`ARCHITECTURE.md` §8.11). **"Byte for byte" and "to the
bit" between the variant and today's scan, below, are the nodes'** (`SPK_PRINT_NODES=1`): on the direct print the two
are read from tables of different spans, each within 8 codes of 65,535 of its own nodes in
`direct_print_variants_checks.py`. A session that sends none of these fields still renders a plain scan.

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `scan_hdr_headroom` | `io.scan_hdr_headroom` | float | `0.0` | 0–16 | SHOOT. Each dye layer's curve moved above its own knee and lifted inside the scan, so the clear base lands at H × today's, untinted. ≤ 1 = today's scan, byte for byte |
| `scan_hdr_stretch` | `io.scan_hdr_stretch` | bool | `false` | — | SHOOT. The SDR rendition: the clear base at the page's white (scan Y 0.98), H = 0.98 / Y_white. Wins over the headroom. Below the first knee the picture is today's, byte for byte |
| `scan_hdr_output_scale` | `io.scan_hdr_output_scale` | float | `1.0` | 1/16–1 | PRINT. The HDR rendition × this after the output's gamut compression (whose lightness roll-off the HDR rendition does not take), so a rendition above white fits; 1/H for H's |
| `grain_seed` | `settings.film_seed` | int | `0` | 0–2³¹−1 | SHOOT. 0 = the film's grain drawn as today (a splitmix64 stream per pipeline: a fresh realisation per render of a session, restarted when a SHOOT edit rebuilds the pipeline); another value is that realisation, so a slide's two renditions carry one grain |

Native-only, declared after `scene_curve`, pinned in `parity_schema.py`'s `NATIVE_ONLY`. What to know
about where they act, and why:

- **The scale node follows the whole of `print_linear`'s fused/unfused branch**, not only
  `node_gamut_compress`: the nodes' default output path on the Mac is the fused
  `spk_xyz_cam16_compress`, so following only the unfused node would miss it. (The direct print has the scale in
  its pass, after the gamut.) The HDR rendition's lightness roll-off is
  dropped through the one flag both CAM16 kernels read (`baked_.cam16_lightness`, `meta[3]`).
- **The grain seed is honoured at both film-side draw sites** (`Pipeline::draw_film_seed`):
  `film_prefix` and the pre-grain checkpoint's restore (§18), so a restored develop and a fresh one
  carry the same grain under one seed. The checkpoint key already includes `grain_seed`.
- `spk_progress` adds, additively, `scan_hdr` {`version`, `headroom`, `stretch`, `output_scale`,
  `y_white`, `y_target`, `y_reached`, `tint`, `knee_stops[3]`, `delta_stops[3]`, `lift_density[3]`}
  (present only when the session's pipeline scans the variant) and an always-present `film_seed`
  (the last film run's realisation; 0x5EED with grain off).
- **Windows refuses the variant** (`windows_unported_error`, `capabilities.backend.unsupported_features`
  gains `scan_hdr`): there is no Vulkan `spk_scan_hdr_expand`. The defaults stay usable there.
- **The medium probe ignores all four** (`medium_probe_params` resets them): the stretch and the HDR rendition are output choices over the film, so §12's medium,
  Scene Placement's window and §19.2's curve are the film's whether Enable HDR is on or not (measured
  2026-11-06 on Provia 100F before the reset: highlight boundary +2.08 EV, +2.15 with the stretch, +3.94
  at H 4 ×1/4). With the slide fields at their defaults the probe key, and so every reply, is unchanged.

Checked (`engine/tests/scan_hdr_checks.py`, against the slide study's data, read from outside this
repository): over Velvia 100, Kodachrome 64, Provia 100F and
Ektachrome 100 — the defaults are today's scan to the bit; the stretch is byte-identical below the
first knee; H 4 over the stretch is within 1/40 stop of no gain there; the clear base lands at its
target untinted; the knees are within 0.1 stop of the study's; one seed is one grain.

### 19.2 `spk_session_hdr_curve` — Enable HDR's gain curve, the session's own (D1, D2)

```c
spk_status spk_session_hdr_curve(spk_session* session, const char* request_json, char** out_json);
```

A fixed per-pair table (`A_H4`) baked at product defaults would ignore the session's paper, minilab
and enlarger; here the curve is computed for the session (`core/hdr_curves.{hpp,cpp}`): family A — the research's
`model2.py` `model_A` / `gain_table` / `finish_table` and model.py's `Medium` / `family_A` /
`ease_top`, statement for statement — on **the medium `spk_scene_latitude` measures**: the same
cached probe (`medium_probe_params`, keyed as §12's medium) and the same 128 samples `medium.ramp_y`
carries, **on the medium's own axis**: mid-grey where the probe exposed it, i.e. `medium.ramp_ev +
medium_shift_ev` (the shift is Exp. Comp. in the product, 0 where the enlarger re-times). So it follows
the film, the paper, minilab and the enlarger; no curve data ships. **In the product, Exp. Comp. does not
change the table**: with the enlarger not re-timed, c only moves the frame along one medium (the print's Y
against film exposure is the same at every c), so a pixel of one SDR Y gets one gain at every c. (Run on
the reply's axis instead, the model read γ₀ and the knee at the *scene's* mid-grey wherever c had put it:
measured 2026-11-06, the table moved 0.6–1.4 stop at c = ±1, ±2, and at c = −6 the knee fell into the
paper's toe and lifted every tone by 1.6 stop.) Then the grain-aware tables over it (`HdrCurveStore::derive`): Ks,
the table smoothed by 0.12 stop in log2 Y with its ends held, and ρ, Ks's slope.

**Request** (NULL, or an object with only these keys; any other key is `SPK_ERR_USER`):

| key | type | default | meaning |
|---|---|---|---|
| `headroom` | number | `4` | H, in [1.0001, 16] (below 1.0001 `derive`'s clamp is not log2 H; the gain would be under 1.5e-4 stop anyway) |
| `clip_ev` | number or null | absent | the frame's clip on `medium.ramp_ev`'s axis (stops over the metered mid-grey, before Exp. Comp.; for a frame with no Scene Placement or Decode curve, log2(clip × the auto-exposure gain / 0.184)). The engine moves it onto the medium's axis by `medium_shift_ev` itself. Given, the expanded ramp is eased into a plateau there (`ease_top`: a cubic Hermite over the 0.75 EV before it, C¹, zero slope at the clip); absent, plain family A. In [−24, 24] |
| `include_ramp` | bool | `false` | also return the model's ramps |

**Reply** (`out_json`, caller-freed with `spk_string_free`):

| key | meaning |
|---|---|
| `version` | the model's identity string |
| `headroom`, `top` | H and log2 H (exactly, as `log2_gain`'s last sample) |
| `domain_log2_y` | `[-12, 0]` |
| `log2_gain` | 256 samples of log2 gain over log2 Y (the SDR picture's relative luminance, CIE Y, read off the Display P3 pixels), evenly over the domain: exactly 0 below the knee, monotone, clamped to [0, log2 H], a straight bridge in log2 Y from the picture's white Y_w to **exactly** log2 H at Y = 1 |
| `ks`, `rho` | 256 each over the same domain: the reference Ks and ρ. ρ is Ks's raw slope, **not** clamped: the per-pixel kernel applies `log2 gain = Ks(L') + κ·clamp(ρ(L'), 0, ρmax)·(log2 Y − L')`, L' the clamped base below (measured 2026-11-06: 135 of the 144 pairs exceed 2 somewhere, up to 4.3 % of samples, max 4.68 on Tri-X) |
| `kappa`, `rho_max` | 1.0 and 2.0 (the reference constants) |
| `detail_clamp` | τ = 0.10 stop, the kernels' clamped base (added 2026-11-09, "candidate C"): the per-pixel kernel reads the local tone no further than τ from the pixel's own, `L' = log2 Y − clamp(log2 Y − L, −τ, τ)`, then `log2 gain = Ks(L') + κ·clamp(ρ(L'), 0, ρmax)·(log2 Y − L')`. The table itself is unchanged by it. The engine has no curve-file surface, so it travels in this reply (no new C entry point). A client that predates it ignores the key |
| `knee_ev`, `knee_log2_y` | the knee: the first EV > 0 on the medium's axis where dM/dEV falls below 0.8 γ₀ (the crossing interpolated, held inside its own sample bracket), and M there. `knee_ev` is reported on the request's axis (the medium's − `medium_shift_ev`), so it moves by −c with Exp. Comp. while the knee's Y does not |
| `delta` | δ: H·2^M(EV_k − δ) = 2^M(EV_k), stops |
| `y_white`, `gamma0` | the ramp's brightest Y; (M(+1) − M(−1))/2 on the medium's axis (under 0.1 is refused: no mid-tone; every real pair measures ≥ 1.14) |
| `eased`, `clip_ev` | whether `ease_top` changed the ramp; the clip given (null when absent) |
| `exposure_ev`, `scan` | the session's Exp. Comp. and `scan_film` (a slide's curve is its film's scan without §19.1's fields: the fallback for a slide whose HDR rendition fails) |
| `medium_shift_ev` | the medium's axis minus the request's: Exp. Comp. in the product, 0 where the enlarger re-times |
| `ramp` | with `include_ramp`: `ev` (561 points: the model's −6 … +8 grid on the medium's axis, reported on the request's, i.e. moved by −`medium_shift_ev`), `log2_y` (M), `log2_y_hdr` (M_H, eased when asked) |

**Refused, with no curve:** a Digital Intermediate session (`digital_intermediate` on a negative:
Cineon codes, no print; `SPK_ERR_USER`); `extended_dynamic_range` on a print (the medium is probed
without it and the EDR stretch moves the picture's knee and white; `SPK_ERR_USER`); a medium the probe
cannot read (`SPK_ERR_GPU`, as `spk_scene_latitude`); a medium family A cannot model — no mid-grey on
the ramp, no gamma at mid-grey (γ₀ under 0.1), no knee past it, a white at or above display white
(`SPK_ERR_USER`). In the product none of these depends on Exp. Comp.: 0 of the 144 pairs is refused at
any c in ±3, ±6, ±8. Where the enlarger re-times (the reference) c changes the medium's shape, and at
c = ±6 22 of 288 curves are refused (none returns a knee outside its bracket). Apply
Film Emulation off never reaches the engine (the app shows Apple's decode and opens no session).

Takes the session's lock. The first call for a medium costs the probe (one 1024 × 8 ramp, ~16 ms on
the M3 Max, shared with `spk_scene_latitude`); every later call is the arithmetic or a per-session
cache keyed on (the medium key, Exp. Comp., H, `clip_ev`, `include_ramp`). A cache miss can run the
GPU probe, so a client calls it on the same serial queue as its renders (`EngineClient`): two sessions
of one engine driven at once abort the process (Metal: a command buffer committed twice), as two
renders always have.

Checked (`engine/tests/hdr_curve_checks.py`, 2026-11-06, 144 pairs: each colour negative on each
colour paper, each silver film on the silver paper, each slide scanned, product defaults, auto-exposure
off): the table's invariants on every pair, plain and eased at +3.5 EV; the table equals the research's own
`model2.py` run on the same ramp to 8e-15; against the reference `A_H4` tables (baked with minilab off), max |Δ log2 gain|
≤ 0.0016 on all 143 non-minilab pairs and 0.243 on Portra 400 → Portra Endura (minilab, which those
tables do not print through); `print_exposure` ×0.5 / ×1 / ×2 moves the knee on an optical pair (Portra
400 / Supra Endura +0.18 / +0.43 / +1.96 EV), through `spk_set_params` exactly as a fresh session, and
not on the minilab pair (§18: minilab's calibrated block does not take it); Exp. Comp. −8 … +8 leaves
the table, γ₀ and the knee's Y as at 0 to the bit on three pairs (minilab default, Vision3 500T / 2383,
XTRA 400 / Endura Premier), `knee_ev` moves by −c, and a scene clip x under c is the clip x + c under 0;
a slide's medium and curve are the same with the stretch, H 4 ×1/4 or a grain seed; `clip_ev` gives a C¹
plateau; the refusals above. `engine/build/hdr_curve_unit` (C++, synthetic media): the knee stays in its
bracket where model.py's crossing extrapolated to 1e7 EV, a γ₀ of 1e-7 is refused, `top` = log2 H.

## 20. `film_format_mm` — 3–300 mm, for 8mm and sheet film (2026-11-11, branch `mac/film-sizes-2026-11-11`)

The oracle's field, unchanged in name, path, type, layer (shoot) and meaning — the frame's **long edge**
in millimetres, which the engine divides by the frame's long edge in pixels for the pitch that sizes grain,
halation and DIR diffusion (`Pipeline::set_source_long_edge`). Only its range moved:

| field | path | type | default | range (was) | live |
|---|---|---|---|---|---|
| `film_format_mm` | `camera.film_format_mm` | float | 35.0 | **3–300** (4–200) | yes |

- **300**: the Mac's Develop › Format offers 4×5, 5×7 and 8×10 sheet film; 8×10's image area is about
  194 × 245 mm, so its long edge is 245 (`FilmFrame.sheet`).
- **3**: it also offers Regular 8mm, whose camera aperture is 4.88 × 3.68 mm (SMPTE ST 231); a gate is
  fixed both ways, so a square picture on it is 3.68 mm long.

Nothing else in the engine assumed 200: the pitch is a division, grain's exact Poisson sampler takes any
mean (PTRS above 10, a sequential search under), and the blurs' sigmas at 3 mm are a third wider than the
4 mm the wire already took. `parity_schema.py` records the range as a known divergence from the oracle
(`KNOWN`), and `engine/src/desktop/preview_host.cpp` checks the same bounds. The app holds every film size
it sends to this range (`FilmParams.filmFormatRange`, `ExportPlan.filmFormatRange`).

## 21. Leaks, the MZ-S line, ks65, `135_sprocket` and the lens (2026-11-11, branch `mac/lens-edge-engine-2026-11-11`)

**Status: in this engine since 2026-11-11.** §21 specifies the film-side effects (light leaks in the
picture, the MZ-S data line and the camera imprint's glow, ks65 perforations, `135_sprocket`, the lens
falloff, Fujifilm's edge stripes) and the lens pass on the source (the diffusion filter and the lens
aberrations). The lens lives in its own files (`core/diffusion_psf.*`, `pipeline/lens.cpp`,
`shaders/lens.metal`); the rest extends the overscan node. What was measured on this engine is marked
**Measured**. PRD: `PRD/PRD-D-lens-film-edge-double-layers-2026-11-11.md` §2.

Checks: `engine/tests/wire_2026_11_checks.py` (the wire), `film_effects_checks.py` (§21.1–§21.4),
`lens_checks.py` (§21.6, `--big` for 48 MP), `diffusion_checks.py` (§21.5, against upstream's
`diffusion.py`), and two cases in `overscan_checks.py`; every one runs with `--base-dylib` against an
engine built at `af5173b9`.

### 21.0 Rules for every field below

- **32 fields, native only, SHOOT, not live**, appended to `kFields` after `grain_seed` and before
  `preview_long_edge`, in one fixed order. `parity_schema.py`'s `NATIVE_ONLY` grows by the same names in
  the same order; `spk_params_schema()` lists every one, so a host learns whether an engine has them from
  the schema, not from `SPK_SCHEMA_VERSION` (still 1: fields added, none renamed or re-ranged).
- **Off is structural.** With every new field at its default the engine renders byte for byte what
  `af5173b9` renders (frames alone, 135 with fog and spool leaks, half-frame pairs, data between frames,
  every 120 format with Vision3, Velvia 100 and Provia 100F and C200 on 135, and the print). Since
  2026-11-11 a Fujifilm colour negative on a 135 format (X-Tra 400, Pro 400H) is that engine's except in
  its factory stripes' bands (§21.4) — on purpose. The lens is not in the
  graph; no new `light_weights` call is made; the overscan kernels' slots 0–260 do not move.
- **Overscan kernel slots.** The block ended at `P_PAIR_ADV = 260`, `P_COUNT = 261`. The new
  slots are appended from 261: `P_LEAK_KIND` … `P_LEAK_CORE` 261–273, `P_LEAK_REAR_*` /
  `P_LEAK_FRONT_*` 274–279, `P_FALLOFF`, `_F`, `_N` 280–282, `P_PERF_DT` 283, `P_COUNT = 284`.
- **Unknown enum values are refused** at an open and in a delta, with the field named
  (`'leak_kind' = 'x' is not one of (off, auto, band, wash, spot)`; `edge` was one on 2026-11-15 only and is
  refused since 2026-11-16, when the edge burn became `leak_edge`, §21.9).
- **The date back changes on purpose** (§21.2): the LED's glow and `date_imprint_ev` 5.5. Every render with
  `date_imprint_active` changes look; nothing more than 1 mm from an imprint moves (measured, max 0.02/255).

### 21.1 Light leaks in the picture

Light that reaches the film without passing the lens, added as exposure on the film in the overscan node
(beside edge fog, before halation): halation, the curves, couplers, grain and the print turn it into colour.
No colour is painted. It works **with Film Edge on or off**: off, the node runs on the identity layout and
lays the format's nominal gate over the frame, so a band still has the long edge it comes from. The node runs
when `overscan_active || date_imprint_active || leak_kind != "off"`.

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `leak_kind` | `film_render.leak.kind` | str | `"off"` | `off` \| `auto` \| `band` \| `wash` \| `spot` | `band`: across the film, 5–14 mm along, brighter at one long edge. `wash`: a graded flood from one end, falling by e in 3.5–6.5 mm. `spot`: the 120 window: an irregular oval core 2–4.5 mm in radius, hot, and the backing paper's scatter around it (120 formats only until 2026-11-15; since then on every format, smaller off 120: §21.8). `auto`: the camera seed picks (135: band 65 % / wash 35 %; 120: 55 / 30 / 15). The edge burn is not a kind: it is `leak_edge` (§21.9), beside any of these or `off` (on 2026-11-15 alone it was `edge` here) |
| `leak_amount` | `film_render.leak.amount` | float | `1.0` | 0–4 | the peak's light, `amount` × 18 % × 2^(6.0 ± 1.5) |
| `leak_rate` | `film_render.leak.rate` | float | `1.0` | 0–1 | the chance this frame shows the camera's leak (frame seed; frames 1–2 ×4 and ≥ 33 ×3 when `overscan_frame_number` is sent). A frame that does not show it takes the copy path, byte for byte |
| `leak_front` | `film_render.leak.front` | float | `-1` | −1, 0–1 | the core's share of front (emulsion-side) light; −1 = the camera seed's (band 0.3–0.7, wash and spot 0) |

**Seeds.** A leak reads `overscan_camera_seed` (the body's bad seal: kind under `auto`, place, edge, width;
stream 21), `overscan_frame_seed` (whether, how strong ±1.5 EV, a ±1.5 mm wobble; stream 22) and
`overscan_frame_number` whenever it is on, with Film Edge on or off — a host sends the three with a leak even
while Film Edge is off, so a frame's leak does not move when Film Edge is switched on.

**Measured** (`film_effects_checks.py`, 1200 × 800, Portra 400 → Supra Endura): the frame seed
moves the camera's band 13.9–15.5 mm (its wobble) and never its bright edge; the camera seed moves it
2.2–24.1 mm. Film Edge on against off, inside the gate: mean 0.02 of a mean leak of 8.4 (8-bit). 64-row
strips (RFC-020) = the whole frame, byte for byte. Tri-X on Multigrade: light without a hue (chroma change
≤ 0.05/255). **The hue path depends on the print.** With the negative-hue node off (`SPK_NEGATIVE_HUE=0`) amount
0.25 / 0.5 / 1 / 2 / 4 prints (82,39,18) 19.3° / (111,51,21) 19.9° / (132,63,25) 21.5° / (147,78,28) 25.0° /
(160,97,32) 30.4°: red → orange → yellow. The default print takes the print's hue
from the negative (2026-11-11) and holds a strong leak near orange: (81,40,19) 20.2° … (161,95,58) 21.4°.
That is the print stage's decision; the leak's light was not retuned for it (AGENTS.md: do not pollute the
material model). With a front share the core goes to near white (207,196,195).

**The wash and the spot, as built (2026-11-11 retune, branch `engine/leak-retune-2026-11-11`).** The owner saw a
wash at amount 1 flood a 135 frame and a 120 spot print as a flat pink disc. Both are shape, in the film stage;
no field, no colour and no print stage changed.

- *Wash.* Exposure `amp · exp(−x / len)` along the film from the leaking end of the gate (x ≥ −len/2: it rises
  a little past the end), times the across-film decay from the bright long edge. `len` is the camera's,
  **3.5–6.5 mm** (it was 8–25). The old range read Full_roll #2's visible climb (~21–26 mm) as the e-length;
  at 2^6 over grey a leak stays visible for ~6.5 e-lengths, so 8–25 mm lit 50–160 mm of film and the whole
  frame, rebate and picture. Not a units slip: positions are film mm throughout (`spk_leak_frame`,
  the canvas). The reference's climb from the picture to yellow-orange is ~6 stops of the leak's hue walk in
  ~21 mm, about 5 mm an e. At amount 1, on a dark frame (`film_effects_checks.py`, 8 camera × 3 frame seeds),
  the far tenth of the frame keeps ≥ 95 % of its unleaked value and the middle column carries ≤ 28 % of the
  end's light (it was −90 % and 78 %). Amount 4 may still flood half the frame.
- *Spot.* Light through the 120 window and the backing paper: `amp · (8 · window + ⅛ · scatter)`, where
  `window = exp(−(ρ/r(θ))⁴)` is the window's image (flat and hot inside, its edge soft) and
  `scatter = exp(−max(ρ − r(θ), 0) / ℓ)` the paper's scatter around it. ρ, θ are taken in the window's frame
  (rotated by the camera's 0–180°, its minor axis × 1/aspect, aspect 0.8–1); `r(θ) = r₀ · (1 + k · (0.55 cos(2θ + φ)
  + 0.30 cos(3θ + 2.7φ + 1.3) + 0.15 cos(5θ + 4.1φ + 2.1)))` with r₀ 2–4.5 mm, k 0.14–0.28, φ the camera's;
  ℓ 1–2.5 mm. The core is 2^3 over the leak's peak, so through the film's own sensitivity (rear light: red,
  green × 0.08, blue × 0.003) it goes past red to yellow; nothing is painted. The five new camera draws come
  after every earlier one (stream 21), so no other draw moves. Measured at amount 1, 8 camera seeds, 6 × 7,
  dark frame: the core's green ≥ 0.68 of its red (was ≤ 0.63), the half-maximum contour's radius varies by
  CV ≥ 0.064 (was ≤ 0.024, a disc), ≤ 9 % of the frame lifted by 5/255 (was up to 44 %) and ≤ 2.0 M 8-bit units of
  light in all (was up to 9.9 M).
- *Unchanged:* `off` is af5173b9's byte for byte; the band (film edge off and on, 135 and 120) is the engine
  before the retune (5c5b890d) byte for byte; the seeds as above.

### 21.2 The MZ-S data line, and the camera imprint's glow

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `date_imprint_data_placement` | `film_render.date_imprint.data_placement` | str | `"gap"` | `gap` \| `perfs` | `gap`: between frames, as before, byte for byte. `perfs`: the Pentax MZ-S line, one `\|`-separated field per gap between perforations along the camera's top rebate, from the gate's leading end, snapped to the layout's perforation phase; a field wider than the gap (2.77 mm) loses words, then characters |
| `date_imprint_data_leader` | `film_render.date_imprint.data_leader` | str | `""` | — | the roll's leader block (`NO.012\|ISO 200\|F15 3`) in the gaps before the gate, drawn only when `overscan_frame_number` is 1 |
| `date_imprint_ev` (changed) | `film_render.date_imprint.exposure_ev` | float | **`5.5`** (was 3.5) | −2–8 | unchanged meaning; the default moves with the glow |

Which field carries the line is the existing rule: **the line alone** is `date_imprint_style = data` with the
line in `date_imprint_text`; **with a date as well**, `style` = `lcd` or `dots`, the date in
`date_imprint_text` and the line in `date_imprint_data_text`. Tokens: `{meter:multi}`, `{meter:center}`,
`{meter:spot}`, `±`, `"`. `perfs` needs a perforated 135 layout (`135`, `135_half`) with Film Edge on;
elsewhere the line is not drawn.

**The glow** (2026-11-10): every camera imprint (the date, the data line, either placement) is the
LED's light through the base, a Gaussian core of 0.018 mm and a tail of 0.09 mm carrying 30 % of the light
(it was one 0.015 mm Gaussian). The factory's edge print keeps its sharp contact exposure.
The masks are softened on the host (`rasterise`, vImage), and the two Gaussians are summed into one mask
there — the light of both layers, one add.

**Measured** (Gold 200, 2400 × 1600, 135): five fields, each centred in its gap to 0.029 mm;
glyphs 0.831 mm; foot 0.74 mm above the gate; the leader on frame 1 only; the line alone (style `data`) draws
on the rebate and never in the picture on **135 and 135_half**; nothing on 120 or with Film Edge off; a
long field is cut to 1.95 mm. The glow: red over the background 1/2/3 px (0.03 mm) out +56/+26/+8 (the
owner's strip +86/+34/+13); core (169,118,36) towards yellow, rim (129,68,26) orange; the in-frame date
+55/+33/+17; the edge print's rim +21.5/−7.2 (no glow).

### 21.3 120 cut from 65 mm cine film: the keyhole perforations

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `overscan_perforation` | `film_render.overscan.perforation` | str | `"none"` | `none` \| `ks65` | 65 mm KS holes (SMPTE 145: 1.981 × 2.794 mm, pitch 4.75) about 0.98 mm from each slit edge, biting ~1.3 mm into the 56 mm gate. 120 formats only (refused on 135). Hole phase: the frame seed's (stream 24); the slitter's ±0.25 mm: the camera's (stream 23). **No 120 edge print is drawn on `ks65`, for any stock** |

**Which stocks may carry it is the host's rule.** The engine draws `ks65` on any stock; the app offers it on
every stock's 120 formats (the owner, 2026-11-11).
**Measured** (120_6x7, 1390 × 1120): pitch 4.751–4.753 mm, holes 1.970–1.975 × 2.784–2.791 mm,
0.97–1.04 mm from the edge, bite 1.22–1.32 mm; the same on Portra 400 as on Vision3 250D; Fujifilm Pro 400H's
120 print (which reads `overscan_edge_text`) disappears under `ks65`; the margin date draws and the holes stay
clear of it (≤ 0.01/255 inside them).

### 21.4 `135_sprocket`, the lens falloff, and Fujifilm's edge stripes

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `overscan_format` (extended) | `film_render.overscan.format` | str | `"135"` | adds `135_sprocket` | a 72 × 36 mm gate on 35 mm film: the film's edges bound the picture, which runs over the perforations and under the edge print. Perforation phase: the frame's, over the whole pitch (stream 26). `square` gate; no date (the panoramic rule); `overscan_pair` refused. The picture handed in is 2 : 1 |
| `overscan_falloff` | `film_render.overscan.falloff` | float | `0.0` | 0–1.5 | cos^n inside the gate × this, n per camera 3.8–4.2 (stream 25), the format's normal lens (135 50, half 30, XPan 45, sprocket 30, 645 75, 6×6 80, 6×7 90, 6×8 105, 6×9 105, 6×12 90, 6×17 90 mm). Picture only: never fog, leaks or the edge print. Any format, Film Edge on only; 0 = off, byte for byte |

Fujifilm's red and green factory edge stripes (green solid 0.33 mm at 2.83 mm from each edge; red 0.65 mm at
3.73 mm, 19 mm on and 19 off, on the print's 19 mm grid; both run across the holes, exposed through the film's
green- and red-sensitive layers) are **the Fujifilm colour negatives' edge, on every 135-gauge format** — `135`,
`135_half`, `135_xpan`, `135_sprocket` — and never on 120 (the only Pro 400H 120 reference, 6 × 7, shows none)
and never on a positive (the owner, 2026-11-11; until then X-Tra 400 on `135_sprocket` only). Film data: a
stock with Fujifilm's negative 135 layout (`Edge135::FujiNeg`) carries them (`edge_stripes_135` in
`overscan.cpp`; the app's `EdgeLook.stripes135`), and `EdgeLook::stripes` adds them to a stock of another
family; a Fujifilm negative added later needs only its row. In the catalogue: **X-Tra 400 and Pro 400H**.
Not C200 (Fujicolor 200, made by Kodak and printed with Kodak's edge, its 135 reference), not Acros II (black
and white, the slides' layout), not Velvia 100 or Provia 100F. Every other stock renders byte for byte as before;
X-Tra 400 and Pro 400H on `135`, `135_half` and `135_xpan` change in the stripes' bands only
(`film_effects_checks.py`: every moved pixel within 13.1–15.6 mm of the film's centre line).
**Measured** (2400 × 1200): gate 72.00 × 36.00; the picture runs to both edges; 16 holes a row,
pitch 4.740, 2.010 mm along; phase 0.13–4.03 mm over six frames; falloff 1 → −2.45 EV 0.5 mm from the ends
(cos⁴ of 30 mm: −2.6 at the very end); falloff 1.5 on a 135 frame moves its rebate by at most 1 of 65535
codes (the couplers' diffusion reaches past the gate); stripes green 55, red 72 on X-Tra 400, 0 on Portra.
On every 135 format (2026-11-11, a near-black frame): green over red 55–56, red over green 71–72 on X-Tra 400;
47 and 67–69 on Pro 400H; 0–1 on Portra 400, C200, Velvia 100 and Provia 100F; Pro 400H on `120_6x7` the base
engine's byte for byte. The app's layout draws the same stripes (`tools/film_edge_parity.py`, 212 cases).

### 21.5 The diffusion filter (柔光镜), camera only

The oracle's `DiffusionFilterParams`, now on the wire; `Pipeline::build`'s refusal is lifted **for the
camera only** (`enlarger.diffusion_filter` stays refused). It is **a pass on the source**, before the film
chain (§21.7).

| field | path | type | default | range |
|---|---|---|---|---|
| `diffusion_filter_active` | `camera.diffusion_filter.active` | bool | `false` | — |
| `diffusion_filter_family` | `…filter_family` | str | `"black_pro_mist"` | `black_pro_mist` \| `pro_mist` \| `glimmerglass` \| `cinebloom` |
| `diffusion_filter_strength` | `…strength` | float | `0.5` | 0–2 |
| `diffusion_filter_spatial_scale` | `…spatial_scale` | float | `1.0` | 0.25–4 |
| `diffusion_filter_halo_warmth` | `…halo_warmth` | float | `0.0` | −1.5–1.5 |
| `diffusion_filter_core_intensity` | `…core_intensity` | float | `1.0` | 0–4 |
| `diffusion_filter_core_size` | `…core_size` | float | `1.0` | 0.25–4 |
| `diffusion_filter_halo_intensity` | `…halo_intensity` | float | `1.0` | 0–4 |
| `diffusion_filter_halo_size` | `…halo_size` | float | `1.0` | 0.25–4 |
| `diffusion_filter_bloom_intensity` | `…bloom_intensity` | float | `1.0` | 0–4 |
| `diffusion_filter_bloom_size` | `…bloom_size` | float | `1.0` | 0.25–4 |

As built: the PSF is `diffusion.py` line for line
(`core/diffusion_psf.*`); it runs on a Gaussian-pyramid basis (the binomial [1 5 10 10 5 1]/32 filters, level
weights a non-negative least-squares fit of the levels' line-spread functions to the PSF's, the mass held)
plus an 11 × 11 core FIR for the exponentials' cusps. The exact path (twenty-odd Gaussians) is kept as the
tests' reference. **Measured** (`diffusion_checks.py`, 43 checks, 89 s): host tables against the
oracle, impulse responses, images in codes, chunked in-place combines byte for byte, an encoded source
decoded/lensed/encoded, and RFC-020 strips = the source filtered first, byte for byte.

### 21.6 Lens aberrations

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `lens_aberrations_active` | `camera.lens_aberrations.active` | bool | `false` | — | the switch |
| `lens_field_curvature_um` | `…field_curvature_um` | float | `0.0` | 0–120 | the isotropic blur's σ at h = 1 |
| `lens_astigmatism_um` | `…astigmatism_um` | float | `0.0` | −120–120 | extra σ, tangential (> 0, the swirl) or radial (< 0), at h = 1 |
| `lens_field_exponent` | `…field_exponent` | float | `2.0` | 1–4 | σ ∝ h^p |
| `lens_sharp_radius` | `…sharp_radius` | float | `0.0` | 0–0.8 | h below which nothing blurs |
| `lens_coma_um` | `…coma_um` | float | `0.0` | −150–150 | the comet's length at h = 1; sign = outward / inward |
| `lens_spherical_amount` | `…spherical_amount` | float | `0.0` | 0–0.6 | the glow's share of the light |
| `lens_spherical_um` | `…spherical_um` | float | `60.0` | 10–400 | the glow's radius (σ = R/2) |
| `lens_lateral_ca_r` | `…lateral_ca_r` | float | `0.0` | −3–3 | red's radial scale against green at h = 1, ‰ |
| `lens_lateral_ca_b` | `…lateral_ca_b` | float | `0.0` | −3–3 | the same for blue |
| `lens_loca_um` | `…loca_um` | float | `0.0` | 0–30 | σ of the defocused channels |
| `lens_loca_sign` | `…loca_sign` | str | `"purple"` | `purple` \| `green` | R and B soft, or G |
| `lens_loca_highlight_gate` | `…loca_highlight_gate` | float | `1.0` | 0–1 | 0 everywhere, 1 on highlight edges only |

h is the distance from the **source** frame's centre over its half-diagonal, so a crop never moves the axis;
sizes are µm on the film at the corner, so every tier shows the same lens. Named lenses (the app's
`LensPreset`: Swirl, Petzval, Vintage, Toy) are host tables of these numbers.
**Measured** (`lens_checks.py`, 54 checks): σ within 0.8 % of the formula, coma slope 3.343 / −3.314
against ±3.333 px per h, energy within 1e-3 (2e-3 lateral CA); chunks of 64/200/333 rows = one, byte for
byte; the engine's render = the source lensed first by the probe, byte for byte, for a frame, a crop, a
mirrored crop, 6×7 and 135 overscan, and in RFC-020 strips; auto exposure meters the lensed light.

### 21.7 Where the lens runs, and what it costs

**On the source, per tier.** `tier_image` (`engine.cpp`) hands every develop, reprint, the meter and the
Scene Latitude statistic the tier's source through the lens (`lensed_tier` → `Pipeline::lens_source`),
made once per lens setting and kept in `TierState::lensed` (keyed by `lens_key`: the lens's fields, the
format and overscan fields that set its pitch, the input's transfer function, and the boost while it is on).
The full tier's copy is file-backed, as the source is; a slider's next value writes over the last one's copy.
`spk_memory_report` reports it per session as `lensed_source_bytes`. The film side, its plan and its RFC-020
strips are what they are with the lens off (`structural` checks the strip plan). The engine has no RFC-035
bands; the aberrations' own chunks carry a lens-private chunk context (`LensChunk`). The pitch is
`fix_film_pitch`'s rule at the image's long edge (the gate's under overscan).
`medium_probe_params` turns leaks and the lens off (the medium is the film's).

Test seams `spk_lens_probe` and `spk_diffusion_psf_json` (in `lens.cpp`) are compiled out under
`SPK_HARDENED`. On Linux/Windows (CMake, Vulkan) the lens and the leaks are refused with a named error
(`windows_unported.cpp`); `diffusion_psf.cpp` is in the portable core.

**45 MP full renders, interleaved** — measured below (§21.7.1).

#### 21.7.1 Measured (2026-11-11, Apple M3 Max)

A synthetic 8256 × 5504 frame (the Z7 II's 45.4 MP), Portra 400 → Portra Endura, 36 mm, halation on, auto
exposure off; a fresh session per sample, five rounds with the case order rotated each round (trap 17);
load average 5–9 during the run (another lane was building). "Full" is the full tier's first develop (the
lens pass and the film side); "again" a second develop of the same session with another film (the lensed
copy kept). The pass alone is `spk_lens_probe` on the same frame: its first run (a new fit, fresh pages) and a
slider's next value over its copy.

| case | full, median (min) | again, median | pool high-water | the pass alone: first / next |
|---|---|---|---|---|
| everything off | 0.78 s (0.76) | 0.67 s | 2,600 MB | — |
| Black Pro-Mist, strength 1 | 0.83 s (0.82) | 0.67 s | 2,600 MB | 63 / 34 ms |
| aberrations strong (the Swirl preset at 100 %: curvature 45, astigmatism +70, p 2, coma 25, spherical 0.08 / 60 µm) | 2.06 s (2.02) | 0.63 s | 2,684 MB | 1,168 / 1,155 ms |
| both | 2.14 s (1.99) | 0.65 s | 2,600 MB | 1,210 / 1,210 ms |

At the live tier (1600 px long) the pass is 3 ms (the filter), 10 ms (Swirl) and 12 ms (both) for a slider's
next value; the filter's first value at a new pitch adds ~100 ms of host-side fit, kept for the process. The
cost is the aberrations' gathers at full resolution, once per setting: a re-develop that keeps the lens
setting does not pay it again. The lensed copy is a file-backed full-tier plane (545 MB at 45 MP),
reported as `lensed_source_bytes`.

### 21.8 The leak's own seed (`leak_seed`) and a spot on every format (2026-11-15, branch `mac/leak-seed-2026-11-15`)

The leak's draws get a seed of their own, so 随机 can re-roll a leak without moving anything else, and `spot`
is made on every format rather than on 120 alone. In the kernel's parameter block `P_LEAK_KIND` is slot 261.

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `leak_kind` | (§21.1) | str | `"off"` | (§21.1) | `spot` is made on **every** `overscan_format`. On 120 it is the window, exactly as in §21.1. Elsewhere it is a pinhole in the shutter curtain or a cracked back, smaller than the window: radius `len` 1.5–3.5 mm (**unconfirmed**: a first pass, which the owner has not judged), its scatter's e-length 1–2.5 mm and its across wobble ±1.5 mm, each × `leak_scale(format)` (the factor a smaller gauge's camera scales them by, the cine `small = min(1, 2·mech)`: 0.5 on `8_super`, 0.7 on `16_super`, 1 on every other format; §24, 2026-11-15). Its centre across the film is `gate_t0 + (0.3…0.7)·gate_across`: inside the gate, off the perforation rows |
| `leak_seed` | `film_render.leak.seed` | int | `0` | 0–2³¹−1 | 0: the leak's draws are the camera's and the frame's, as before. ≠ 0: both leak streams (camera 21, frame 22) are seeded from it alone — where it falls, its edge, width, tilt, a spot's shape, an edge burn's (§21.9), the ±1.5 EV jitter, the wobble and whether it shows (`leak_rate`) — and no other stream reads it, so nothing else in the render moves. SHOOT, not live. Native-only, after `scene_layers` and before `preview_long_edge` (since 2026-11-16 with `leak_edge`, §21.9, between them; `parity_schema.py`'s `NATIVE_ONLY` likewise) |
| `leak_camera_seed` | `film_render.leak.camera_seed` | int | `-1` | −1…2³¹−1 | Captured camera draw source, SHOOT, non-live |
| `leak_frame_seed` | `film_render.leak.frame_seed` | int | `-1` | −1…2³¹−1 | Captured frame draw source, SHOOT, non-live |

**Saved camera leaks (2.5.1).** The two optional native fields follow `leak_edge` in the order above.
A nonzero `leak_seed` still wins. Otherwise, if both fields are nonnegative, substitute their values
for the camera and frame seeds in §21.1 streams 21 and 22, including the edge burn. When the film edge
is off, replay the leak's nominal gate offsets (stream 1) as well. A visible film edge always uses
the destination gate, so its physical position relative to the leak can differ. Zero is valid.
If either is absent (−1), both streams use the original overscan seeds. Reset both fields to −1 when
leaving a saved leak in a reused session. The host checks both names before sending either.
Replay preserves the draws. The target format still determines physical size and the auto kind mapping,
and the target frame number and leak rate still determine batch weighting. No overscan parameters change.

- **Draws.** A spot off 120 reads the same camera draws as the window, through the ranges above: no draw
  is added for it, and since a spot off 120 was refused before, no render that was made moves. `auto` on 135
  still picks band 65 % / wash 35 % from `u_kind`; a spot is reached there only by `spot`.
- **The seed's streams** are `stream(c, camera, 21)` and `stream(c ^ (c << 32), frame, 22)` with
  `c = uint32(leak_seed) | 2³¹`: bit 31 is no camera or frame seed's (both 0…2³¹−1), so a seeded leak is never a
  body's. With the film edge off the nominal gate is still the body's (±0.1 mm on 135, ±0.15–0.45 mm on 120), so
  under one seed another body moves a band by at most that (measured ≤ 4.0 codes of 255); the edge burn, which
  is measured from the film's edge, moves with it against the picture by the same ±0.1–0.45 mm. **A seeded `auto`
  draws its kind from the seed** (`u_kind`), so 随机 can change which kind `auto` shows.
- **The spot's angle at its exact centre** is set, not asked for (`th = rho > 0 ? atan2(q.y, q.x) : 0`): at ρ = 0 the result does not depend on the angle, so no pixel moves (below).
- **A host learns all three from the schema** (`leak_seed` present): the seed, `spot` everywhere, and `edge`
  (§21.9) came in together. The Mac app's `EngineFeatures.leakSeed`. (Since 2026-11-16 the edge burn is
  learnt from its own field, `leak_edge`: `EngineFeatures.leakEdge`.)
- **Measured** (`film_effects_checks.py --only-seed`, six cameras, Portra 400 → Supra Endura, film edge off):
  the spot's half-level radius 2.1–4.3 mm on 135, the same cameras' 120 window 2.8–5.6 mm, every one larger;
  every off-120 centre 0.31–0.51 of the gate across; with the film edge on, inside the gate. Two seeds differ by
  56–196 codes on every kind (band, wash, spot, auto, edge; 135 and 120); seed 0 = none sent, byte for byte.
  Against main's engine (`058f0248`, built from `git archive` in a scratch directory): `auto`/`band`/`wash` on 135,
  `auto`/`spot` on 120, `auto` on the half frame and `auto` on 135 with the film edge on, byte for byte
  (six cameras each; `--seed-base-dylib`), and 680 of 680 renders of a wider set (every kind 120 and 135, the
  film edge on and off, ks65, fog and spool leaks on, three amounts, 6 cameras × 3 frames) byte for byte.

### 21.9 The edge burn: `leak_edge` (2026-11-15 as `leak_kind = edge`, branch `mac/leak-seed-2026-11-15`; its own field beside the kind since 2026-11-16, branch `mac/leak-edge-layer-2026-11-16`)

**Since 2026-11-16 the edge burn is not a kind but a layer beside it** (the owner's hand test of 2026-11-16: "we
should be able to select it together with other leak methods, separate strength control should be there"). A
frame can have `band` + the edge burn, each at its own strength; or the edge burn alone (`leak_kind = off`).

| field | path | type | default | range | meaning |
|---|---|---|---|---|---|
| `leak_edge` | `film_render.leak.edge` | float | `0` | 0–4 | the edge burn's strength, on `leak_amount`'s scale: its peak is `leak_edge × 18 % × 2^(6 ± 1.5)`, the rim `kEdgeBoost` = 2⁵ over it (below). **0 = none**: nothing is laid out, the kernel reads none of its slots, byte for byte as before. SHOOT, not live. Native-only, after `leak_seed` and before `preview_long_edge` (`parity_schema.py`'s `NATIVE_ONLY` likewise) |

- **What it shares with the kind:** the leak's two streams and so `leak_seed` (one 随机 re-rolls both), the
  frame's `u_jit` (the ±1.5 EV: a frame that leaks strongly burns strongly), `u_show` (`leak_rate`: a frame
  shows both or neither), `u_edge` (the burn's stronger edge is the band's bright edge, one camera's gap), the
  rear and front light, and `leak_front` when it is sent (−1: the kind's camera share for the kind, 0–0.1 for the
  burn, each its own). **What is its own:** its strength (`leak_edge`; `leak_amount` is the kind's alone) and its
  peak, so a kind at amount 0 leaves the burn byte for byte as alone, and the burn at 0 leaves the kind.
- **Both add as exposure**, in `leak_field`: the kind's part (`leak_kind_field`, §21.1, unchanged), then the
  burn's added to it (`leak_edge`). With the kind off the kind's part is 0 and the sum is the burn's to the bit.
- **`leak_kind = edge` is refused** (§21.0's list). It was never in a release (2026-11-15's builds only); a host
  that stored it maps it to `off` + `leak_edge` = its `leak_amount` (the Mac app does, on reading an edit), which
  renders the same picture **byte for byte** (below). The engine keeps no alias: one meaning per value.
- **The node** runs for `leak_kind != off || leak_edge > 0` (the film edge off included; the node count, the
  bare-frame path `spk_leak_frame` and the Windows refusal likewise).
- **Kernel slots**, appended after the cine slots (§24, 304–310): `P_EDGE_AMP` 311 (the burn's peak; > 0 is it
  on), `P_EDGE_FRONT` 312; `P_COUNT = 313`. `P_LEAK_KIND` is 1–3 or 0; the burn's slots 284–303 below keep their
  places and are filled only while `P_EDGE_AMP` > 0. No draw is added or moved.
- **Measured** (2026-11-16): against the integration head's engine (`71f2d0cf`, built from `git archive` in a
  scratch directory), 770 renders with no burn (every kind incl. `off`, 135 and 120_6x7 film edge off, 135 with fog
  and spool leaks and 645 film edge on, three amounts, ks65, seeded band, half frame, rate 0.25; 6 cameras × 3
  frames) byte for byte with `leak_edge` unsent and sent at 0; and 180 cases of that engine's `leak_kind = edge`
  at amount a (0.5–4; 135 and 645 film edge off and on, ks65, Super 8, 16 mm, a seed with `leak_front` 0.4,
  rate 0.25) byte for byte this engine's `off` + `leak_edge = a` and `band` at amount 0 + `leak_edge = a`.
  `film_effects_checks.py`'s `leak_edge_layer`: with band, wash, spot and auto, film edge on (135, 645) and off
  (135), two cameras each, the burn is drawn together as alone (over its own pixels the pair's mean ≥ the burn's alone − 1 code, and > the kind's alone + 8), and
  away from it (no channel moved by the burn alone, 3 px margin) the kind is its own to ≤ 0.01 codes.

The rest of this section is the burn as it was made on 2026-11-15, unchanged but for the strength's name: read
`leak_amount` in it as `leak_edge`, and "kind 4" as "`P_EDGE_AMP` > 0".

A loosely wound ("fat") roll: light past the spool's flanges (120,
under the backing paper) or through the cassette's felt lip (135) creeps in along **both long edges of the
film**, burning them to yellow at the very edge, through orange to deep red and to nothing within a few
millimetres. The owner's sample: a 645 frame on HARMAN 120 (`research/467641ad92690ac04ee9457d943677a4.jpg`,
21.4 px/mm), the burn continuous through the rebate and the edge print, deeper and stronger on one side, its inner
boundary slowly wavy along the film.

**Light, not paint.** The burn is exposure on the film in the same pass as every leak (`leak_field`), lit by the
leak's own two lights through this film's own sensitivity: rear (through the base: the paper side of a 120 roll —
red first, green × 0.08, blue × 0.003) and a little front (on the emulsion, at the very edge). At 2¹¹ over 18 %
grey the rear light alone saturates the red and green layers and the print goes to yellow; further in it walks
back through orange to red, exactly the hue path of §21.1, which is the film's and the print's.

**How it relates to `overscan_leaks`** (§13, 片边 › 细节's spool leaks). The same cause, taken much further, and
kept apart: the spool leaks are short Gaussian blobs at the long edges, Film Edge only, lit by the fog's 2800 K
front light (`fog_rgb`); the edge burn is continuous along the whole film, the leak's 5500 K rear-and-front light,
and works with the Film Edge off too. Both may be on: they add as exposure in `spk_overscan_canvas` (the fog's sum,
then `leak_field`), never as paint. The burn reuses their physics where it is right — an exponential fall inward
from the edge (`exp(−d/λ)`, as each blob's `exp(−dd/σ_t)`), slowly varying along the film — and the leak's light
where they differ.

| field | meaning for `edge` (2026-11-15; since 2026-11-16 read `leak_edge` for `leak_amount`, above) |
|---|---|
| `leak_kind` | `edge`. Made on every format; `auto` never picks it (since 2026-11-16: any kind, or `off`) |
| `leak_amount` | the leak's peak as for every kind (`amount × 18 % × 2^(6 ± 1.5)`); the burn's rim is `kEdgeBoost` = 2⁵ over it, so at amount 1 the rim is 2¹¹ over grey (more aggressive than a band at 1, by design), 4 clips it to its widest |
| `leak_rate` | whether this frame shows it, as for every kind |
| `leak_front` | the front share at the very edge; −1 = the camera's (0–0.1) |
| `leak_seed` | re-rolls every draw below (§21.8) |

The exposure at film position (s, t), for each long edge k (0 at t = 0, 1 at t = W), `d` the distance from it:

```
w(s)  = 0.55 sin(k1·s' + φ1k) + 0.33 sin(k2·s' + φ2k) + 0.12 sin(2.9 k2·s' + φ1k + φ2k)     s' = s + shift
w2(s) = 0.6 sin(k1·s' + φ2k + 2.1) + 0.4 sin(k2·s' + φ1k + 0.7)
λk(s) = λk · exp(Uk · w(s))                         the undulating depth: tongues and shoulders
Sk(s) = Sk · 2^(J · (0.6 w + 0.4 w2))               the strength's own swing
p     = exp(−d/λk) + T · exp(−d/(R·λk))             the hot burn and the paper's (the felt's) scatter
      + [perforated] H · exp(−dh/(R·λk))            dh: the distance to the hole rows' band (0 inside it)
E     = amp · Σk Sk(s) · ((1 − f) · p · rear + f · exp(−d/(C·λk)) · front)
```

Only on the film (0 ≤ t ≤ W): an open carrier's canvas beyond the film is not burnt. The constants
(`overscan.cpp`, beside `kLeakEv0`), **every one fitted by eye against the owner's one sample, on Portra 400 →
Supra Endura, 2026-11-15; none is measured on a real roll**:

| constant | value | what |
|---|---|---|
| `kEdgeBoost` | 32 | the stronger edge's rim, × the leak's peak |
| `kEdgeWeak0`, `…Span` | 0.3, 1.5 | the other edge: 2^−(0.3…1.8) of it |
| `kEdgeLen` | 0.004 × W | the hot part's e-length λ, × 0.75…1.25 per edge: 0.18–0.31 mm on 120 (W 61), 0.11–0.18 mm on 135 (W 35) |
| `kEdgeTail` T, `kEdgeTailLen` R | 0.005, 3.5 | the scatter beyond it: 2^−7.6 of the rim, 3.5 × as long — what reaches into the picture in places |
| `kEdgeUnd0`, `…Span` U | 0.3, 0.25 | the undulation's depth, λ × exp(±(0.3…0.55)) |
| `kEdgeWave1Lo…Hi`, `kEdgeWave2Lo…Hi` | 18–40 mm, 5–12 mm | the two wavelengths along the film on 120, × W/61 on other gauges |
| `kEdgeJit` J | 0.7 | the strength's swing along the film, ± stops |
| `kEdgeCore` C | 0.5 | the front light's e-length, × λ |
| `kEdgeFront0`, `…Span` | 0, 0.1 | the camera's front share f |
| `kEdgeHoles0`, `…Span` H | 0.02, 0.05 | on a perforated film, the light the holes' cut walls let in, × the rim |

**Per gauge: the depth scales with the film's width** (λ ∝ W; the wavelengths too), not a constant — a fat
roll's gap opens with its flange. So a 135 burn is 35/61 of a 120 one, and a smaller gauge (the cine stage's) is
scaled by its own width with no further rule. **On a perforated film** (135 and its family; 120 with `ks65`) the
holes' cut walls let the same light in (the felt-lip light reaching the hole rows), so the burn also lies on the
hole rows, between the holes (the band `perf_edge`…`perf_edge + perf_h` from each edge; with the film edge off,
135's 2.00…4.80 mm), and its glow reaches out from there: on 135 the burn falls from the edge to ~1.3 mm, then
rises again towards the holes. A hole itself is a hole (no film, no burn).

**Draws** (all after every earlier draw of their stream, so no other leak moves): camera stream 21, after
`u_spot_phase`: `u_eg_weak, u_eg_len0, u_eg_len1, u_eg_k1, u_eg_k2, u_eg_ph0…3, u_eg_und0, u_eg_und1, u_eg_holes,
u_eg_front` (13); frame stream 22, after `u_wob_t`: `u_eg_shift` (the frame's place along the roll's pattern,
0–300 mm, so each frame shows another stretch of its camera's burn). It also reads §21.1's `u_edge` (which edge is
the stronger), `u_jit` (±1.5 EV) and `u_show` (`leak_rate`). They are drawn whatever the kind, so changing the
kind moves nothing else.

**Kernel slots**, appended after `P_PERF_DT = 283`: `P_EDGE_S` 284–285, `P_EDGE_L` 286–287, `P_EDGE_U`
288–289, `P_EDGE_K` 290–291, `P_EDGE_PH` 292–295, `P_EDGE_JIT` 296, `P_EDGE_CORE` 297, `P_EDGE_P0` 298, `P_EDGE_P1`
299, `P_EDGE_PA` 300, `P_EDGE_SHIFT` 301, `P_EDGE_TAIL` 302, `P_EDGE_TLEN` 303; `P_COUNT = 304`. Each is 0 on every
render without the burn; `leak_field` reads them only for kind 4 (since 2026-11-16: only while `P_EDGE_AMP` > 0).

**With the Film Edge off** the node lays the format's nominal gate over the frame (§21.1), so only what reaches
into the picture shows: on 135 a fringe along both long edges of the picture (the hole rows' glow is 0.55 mm
from the gate); on 120, whose rebate is 2.5 mm, a faint fringe where the undulation's tongues reach in, often
nothing at amount 1 — as on the sample, where the burn stays in the rebate.

**Measured** (`film_effects_checks.py`, `leak_seed_spot_edge`, Portra 400 → Supra Endura, a dark flat frame):
both long edges lit on 120_645 and 135 (six cameras: the stronger rim 572–656 codes summed over RGB, the weaker
486–588); on average (six cameras, both edges) falling from the edge inward in 0.25 mm bins — 120_645, 0–2 mm:
535 379 275 228 189 143 104 69; 135, 0–1.25 mm: 460 263 189 141 133; the frame's middle untouched (< 3 codes);
on 135 the hole rows lit between the holes (90th percentile 157 codes 2.4–4.4 mm in); film edge off, the
picture's middle untouched; energy rising with `leak_amount` 0.5 / 1 / 2 / 4 (2.2 / 4.4 / 7.8 / 12.5 M);
amount 0 and rate 0 byte for byte none; 64-row strips = the whole frame.

**Where it is not the sample** (the look, 2026-11-15, by eye): the sample is a lab scan of the negative; this is
the print. The print caps red near 170 of 255 (§21.1), and with the print's hue from the negative a strong leak
holds near orange, so the burn's middle reads amber-brown where the sample's is a saturated orange-red (244, 72,
6), and its faint tail brown-red where the sample's is red (114, 28, 3). The shape — the yellow rim, the depth
(≈ 1–2 mm on 120), the slow wavy inner boundary, the two edges' difference, the edge print running through the
burn — is matched, except that this engine's 120 edge print sits ~1.5–2.5 mm in, where at amount 1 the burn is
already orange-brown, so the print stays legible through it at amounts 1 and 2 (seen) rather than being swallowed; the colour is the print stage's, and was not retuned (AGENTS.md: do not pollute the
material model).

## 22. `spk_trim_pool` — the render pool given back on the host's word (2026-11-13, branch `mac/memory-16gb-2026-11-13`)

```c
size_t spk_trim_pool(spk_engine* engine, size_t keep_bytes);
```

- Frees the pooled render buffers that no node or Image holds (`refs == 0`, free or pending), the largest first,
  until the pool holds at most `keep_bytes`, and returns the bytes freed. `keep_bytes = 0` is everything idle.
- It is the same `Gpu::trim_pool` that RFC-020 §3.1's idle timer and §3.2's memory-pressure source call, and adds
  no policy of its own. Sessions, their sources and cached negatives, and the baked tables are untouched: no wire
  field, render or reprint changes (`tools/engine_smoke.sh mac`: 8 of 8 render sha256 equal against main).
- It takes the pool's own lock, not the engine's, so it is safe beside a render on another thread, which then
  allocates again what it needs. A null engine frees 0. It cannot fail.
- The Mac app calls it from `SpkEngine.trim()`: a job waiting for memory, a memory-pressure event (warning or
  critical), a reclaim for a job someone waits on, and the queue idle for 5 s (`RenderQueue.idleTrimAfter`).
- `spk_memory_report`'s `pool.total_bytes` shows the effect. Not a wire change: no JSON field is added.

## 23. 场景 layers — `spk_set_scene_layers` and `scene_layers` (2026-11-13, branch `mac/masks-2026-11-13`; RFC-052 §6)

RFC-052's 场景 stage: a local amount of Film Exposure, and of a filter on the light, before the film. The host
bakes each layer's mask (RFC-052 §4, `MaskBaker`) and hands the planes over by a call; the wire carries only the
stamp that names them. RFC-052 called this §22; the memory branch had taken §22 (`spk_trim_pool`) first.

```c
typedef struct spk_scene_layer {
    void*    plane;        /* id<MTLBuffer> of the engine's device: 16-bit unorm, row-major, top row first, tight */
    uint32_t width, height;
    float    log_gain[3];  /* g, natural log of a gain on the cone responses, at full coverage */
    float    coverage;     /* on · opacity, 0…1 */
} spk_scene_layer;

spk_status spk_set_scene_layers(spk_session* session, const spk_scene_layer* layers, uint32_t count,
                                const float frame_to_source[9], const char* stamp, char** out_json);
```

| field | path | type | default | meaning |
|---|---|---|---|---|
| `scene_layers` | `camera.scene_layers` | str | `""` | the stamp of the set the develop is of. Native-only, SHOOT, not live; after `overscan_falloff` |

- **The plane.** `width × height` uint16 (0 none, 65535 full) in source space S (RFC-052 §3: after EXIF
  orientation and the decoder's lens correction, before any cut; origin top-left, x right, y down). Texel
  (i, j)'s centre is S = ((i + 0.5)/width, (j + 0.5)/height). The engine samples it by hand, bilinear between
  texel centres, clamped at the plane's edge, and 0 outside S. Any size from 1 to 16384 a side; a constant
  plane samples to itself exactly (an all-65535 plane is 1.0 everywhere). Borrowed with a retain
  (`Gpu::borrow`) and held until the next call or the session's release: **the host never writes into a plane
  it has handed over**. Its bytes are the host's and are not in `spk_memory_report`.
- **`frame_to_source`**: the handed frame's normalised coordinates → S, row-major 3 × 3 on the column (x, y, 1)
  (divided by the third row when it is not 1), (0, 0)–(1, 1) the frame's corners. NULL is the identity, which
  it is unless the host cut or mirrored the frame itself (`HostCut`). The engine composes it, per pixel, with
  its own cut inverted: `spk_geometry_source_px` (`spk_common.h`), the one function `spk_geometry_resample_df`
  cuts the picture with, gives the handed frame's pixel (centres at integers, before the clamp), normalised as
  (p + 0.5)/N.
- **The gain.** `log_gain` = g of RFC-052 §6.1: e·ln2·(1, 1, 1) for e stops, plus ln w(τ, ν) for a colour delta,
  in the cone space `C = M_CAT16 · M_(working RGB → XYZ)` — the session's `input_color_space`, its own white, no
  adaptation; the CAT16 matrix is the engine's baked `colour/cat/CAT16`. The reply carries C as `rgb_to_cone`
  and its inverse as `cone_to_rgb` (row-major, out[i] = Σ_j m[3i + j] x[j]); a host computing w asks for C
  rather than keeping its own copy (trap 28). k(x) = coverage · mask(x); G(x) = Σ k g;
  RGB′ = C⁻¹ · diag(exp G) · C · RGB. With no colour delta in any layer at coverage > 0 (the three components of
  every g equal) the node is the scalar gain 2^(Σ k e), e = g/ln2 narrowed to float, and runs no matrix; on the
  colour path a pixel whose G is 0 is written back unchanged.
- **The stamp is a check that can fire.** A render (`spk_render`, `spk_reprint`, every tier) whose wire names a
  stamp that is not the held set's is refused with `SPK_ERR_USER`, both named: `scene_layers: the render's wire
  names 's2' but the session holds 's1' (spk_set_scene_layers)` (or `holds no set`). Every other caller of the
  negative (`spk_preview_stock_lut`, `spk_export_di`, `spk_render_digital_intermediate`) is refused the same way
  in `negative_for`, and the node itself refuses as a backstop. A wire of `""` is never refused: the node is not
  dispatched, whatever is held, and the render is the engine without the feature to the bit.
- **What the call drops**: every tier's cached negative (a reprint after it develops again, of the new planes),
  and the pre-grain disk checkpoint (keyed by the wire, so a stamp the host reuses would otherwise restore the old
  picture). Not the decoded source, not the lens's kept copy (`TierState::lensed`), not the meter. A new stamp on
  the wire is a SHOOT field and not live: `spk_set_params` drops the negative and rebuilds the pipeline, as for
  any such field.
- **Where**: `node_scene_layers` (`scene_layers.cpp`, kernel `spk_scene_layers` in `scene_layers.metal`) in
  `film_scale_and_expose`, after `node_scene_latitude` and before `node_scene_curve`: after the meter (which never
  sees a layer, nor does `spk_scene_latitude`'s statistic or its after-transform rows), before the spectral
  upsample, before `overscan`. Pointwise and band-able (it reads `band_row0_`). The medium probe
  (`medium_probe_params`) clears the stamp, so `spk_scene_latitude`'s medium and `spk_session_hdr_curve` are
  the film and paper's and not the edit's. Not under `debug.lut_mode`.
- `out_json` (may be NULL): `stamp`, `count`, `colour`, `plane_bytes`, `working_space`, `rgb_to_cone`,
  `cone_to_rgb`, `frame_to_source`. Refused with `SPK_ERR_INVALID_ARG`: more than 8 layers, a null plane, a side
  of 0 or above 16384, a coverage outside [0, 1], a gain or matrix entry that is not finite, a plane from another
  device or shorter than `width × height × 2` bytes.
- The CMake targets (Windows, Linux) refuse the call with `SPK_ERR_UNSUPPORTED` and a stamp at build and in a
  delta (`windows_unported.*`), as they refuse the lens. The test seam `SPK_SCENE_LAYERS_BREAK` (one term of the
  cut broken for the mask alone, `scene_layers_checks gates 4`) is compiled out under `SPK_HARDENED`.

Checked (`engine/tests/scene_layers_checks.cpp`, built by `engine/build.sh tests`; `scene_layers_checks
engine/resources gates`: 100 checks, 0 failed, 18 s, on the device's own `MTLBuffer`s), Portra 400 → Portra Endura
(the minilab path), product defaults, full tier of synthetic frames:

- **A full mask is Film Exposure** (RFC-052 §10.1): one layer k ≡ 1 of e stops at Exp. Comp. 0.3 against Exp. Comp.
  0.3 + e, e ∈ {−2, −0.5, +0.5, +2}: at most 1 count (1.5e-5), mean ≤ 0.007 counts, with and without Scene
  Latitude and a Decode curve on; 0 counts at ±2. The same on the Digital Intermediate, on a slide's scan, plain
  and HDR (headroom 4), and on a film edge's whole canvas (135, halation off): 0 counts at +1. With the node moved after the Decode curve (RFC-052 §6.3's rejected place,
  built once to see the gate fail) the curve cases differ by 468–2895 counts. The colour path: a full-mask gain
  (0.12, −0.04, −0.20) against C⁻¹·diag(exp g)·C applied to the input in double: at most 1 count; with C handed to
  the kernel transposed (trap 20) 6916. `rgb_to_cone` equals M16 · colour-science's ProPhoto matrix to 0.
- **Neutral** (§10.2): no call, a set held under a wire of "", a named empty set, coverage 0, zero gains, and a
  colour layer whose mask is 0 everywhere, each on the defaults, Scene Latitude + a Decode curve, a cut (crop,
  straighten, turn, flip) and RFC-020's strips: sha256 equal to the render without the field, and those equal to
  main's build (047a0b9e) through the same driver; `tools/engine_smoke.sh mac` 8 of 8 sha256 equal against it. Two
  layers (one colour) through a cut, striped at 97 rows, equal the whole render (red when the node is handed row 0
  for every band).
- **The meter** (§10.3): `spk_solve("exposure")` and the EV a render applied, with and without a +2 layer over half
  the frame, for balanced, center-weighted and protect-highlights: equal to the last digit.
- **Geometry** (§10.4, the engine's part): a hard-edged target in the picture and the same rectangle as a mask, found
  independently on the output (each thresholded where its own interpolation weight is 0.5), through identity, a crop,
  crop + straighten 7°, each quarter turn, both flips, crop + straighten −5° + turn + flip, a host cut, a host cut +
  straighten 4° + turn 3, and a mirrored host cut + flip: symmetric edge distance at most 1.0 px (0 on every case
  without a straighten; mean ≤ 0.03 px with a 750 × 500 plane, ≤ 0.30 px with a 1024 × 683 one, whose texels move
  its edge by up to half a texel). Each term broken for the mask alone (`SPK_SCENE_LAYERS_BREAK`: crop x, crop y,
  scale x, scale y, rotation, turns, flip h, flip v) and each of `frame_to_source`'s nine entries + 0.01: 3–148 px,
  red; a host cut handed as the identity: 150 px.
- **One negative** (§10.5): 2400 × 1600 at 1:1, grain on (seed 11), a soft ramp of k from 0 to 1 over 960 px at
  +1.5 stops, against nine uniform develops at the exposures it passes through (Exp. Comp. q·1.5, q = 0…1, q = ½ the
  edge's mean): the grain's σ per 48-px column bin, each column's mean removed, over σ of the uniform develop at that
  bin's exposure: |σ/σ(exposure) − 1| ≤ 0.009, against the uniform develops' own bin-to-bin spread of 0.011. The
  same statistic on two developments blended across the edge (RFC-052 §2.1's rejected design): 0.39.
- **The stamp**: a stamp with no set, a stamp other than the held one, on `spk_render`, `spk_reprint` and the live
  tier: `SPK_ERR_USER`, both named (red with the session's refusal removed: the node's backstop then fails it as
  `SPK_ERR_GPU`). **The negative**: after a new plane under the same stamp, `spk_reprint` develops again
  (`negative_was_cached` 0) and is a fresh session's render to the bit (red without the drop: the old picture, 0
  counts from it); the source and the lens's kept copy are kept.
- **Cost** (§10.6), interleaved, three rounds, a fresh process per case, M3 Max under load 5.4–9.3 (another agent's
  Xcode build): a full develop at 24 MP 380 / 387 / 386 / 395 ms for 0 / 1 / 4 / 8 layers (median), 45 MP 669 / 675 /
  685 / 692 ms; the second develop of the session 237–243 and 458–464 ms whatever the count; the live tier (2400 px)
  49–53 ms. The node alone (`SPEKTRALAB_NODE_TIMINGS`): 2.5–2.8 / 2.9–3.2 / 4.2–4.6 ms at 24 MP and 4.7–5.2 /
  5.3 / 8.0–8.5 ms at 45 MP for 1 / 4 / 8 layers. A stroke (`spk_set_params` with a new stamp, which rebuilds the
  pipeline, then `spk_set_scene_layers`) 6.4–7.2 ms. Peak `phys_footprint` above the process's own holding before
  the open: 1,666 MB at 24 MP and 3,056 MB at 45 MP with 0 and with 8 layers alike; the planes (21 MB each at
  4096 px) are the host's, on top.
- The parity harnesses (`docs/agents/BUILD-AND-TEST.md`), drivers rebuilt: `parity_setup` 227 quantities, 0 failed;
  `parity_schema` 137 fields, `scene_layers` pinned native-only; `parity_render` 27 cases, 0 failed, 48 s
  (main's build: 47 s, the same output); `parity_session` 137 fields, 0 failed (`scene_layers` refused by name,
  the walk holding no set); `parity_grain` 9 levels, 0 failed; `parity_lut` 3 stocks, 0 failed; `gpu_smoke` and
  `check_math_guard.sh` green.

## 24. The cine gauges: `8_super`, `16_super`, `35_4perf`, `65_5perf`, `65_15perf` (2026-11-15, branch `mac/cine-formats-2026-11-15`)

Motion-picture camera negatives as a lab's overscan scan shows them. Five new **values** of `overscan_format`; **no
new field**, no new schema entry. Their kernel slots are **304–310** (`P_COUNT` 311; 313 since §21.9's 2026-11-16
slots), and `film_and_gate` is shared by the layout and the Film-Edge-off leak path. `16_super` is Super 16, from
SMPTE 109 and 201M (below). Every
existing format renders the engine of `cc20c683` byte for byte, film edge on and off, every leak kind and
`leak_seed` included, and its geometry JSON is the same string (`cine_edge_checks.py --base-dylib`; 518 renders and
285 geometries in the stage's scratch comparison).

| `overscan_format` | film | gate across × along | holes | a frame | canvas along the film |
|---|---|---|---|---|---|
| `8_super` | 7.976 (SMPTE 149) | 5.79 × 4.01 (the owner's reference frame, not SMPTE's 5.69 × 4.22), 1.47 from the perforated edge | KS-style 0.914 across × 1.143 along, r 0.13, 0.51 from the edge, pitch 4.234, **one row, the t-low edge** (the picture's right on a film running down a landscape picture) | 1, centred on the frame | 3:2 of the film's width (5.317): the frame and a sliver of each neighbour |
| `16_super` | 15.95 (0.628 in, SMPTE 109) | **12.35 × 7.50**, 2.825 from the perforated edge | 1.829 across × 1.270 along (0.0720 × 0.0500 in), r 0.25 (0.010 in), 0.902 from the edge (0.0355 in), pitch **7.605** (1R-2994, SMPTE 109; Kodak's 16 mm camera negatives are short pitch), **one row, the t-high edge** (the picture's left, as on the owner's scan) | 1, **centred on the frame line** | 16:9 of the film's width (8.972): the frame and a sliver of each neighbour |
| `35_4perf` | 35.0 | 24.89 × 18.67 (full / Super 35 aperture, 0.980 × 0.735 in), centred | **Bell & Howell** 2.794 across × 1.854 along (a disc cut flat along, corners 0.127), 2.01 from the edge, pitch 4.740, both edges | 4, the frame line midway between two | one advance, 18.96 (single frame) |
| `65_5perf` | 64.97 | 52.63 × 23.01 (2.072 × 0.906 in), centred | KS 2.794 × 1.981, r 0.51, 2.97 from the edge, pitch 4.75 (`ks65`'s, SMPTE 145), both edges | 5 | one advance, 23.75 (single frame) |
| `65_15perf` | 64.97 | 52.63 × 70.41 (the film running across a landscape picture; 2.772 × 2.072 in) | as `65_5perf` | 15 | one advance, 71.25 (single frame) |

(mm; `kCine` in `overscan.cpp` holds every number, one row a gauge, each with its source.)

- **16 mm's numbers.** The gate is SMPTE 201M-1996's type W (Super 16) camera aperture image: A = 12.35 mm nominal
  across, B = 7.42 +0.15/−0 along, its centre C = 9.00 mm from the reference edge (the perforated one), so its near
  side 2.825 (D, max) and far side 15.175 (E, min). B is taken as **7.50**, inside its tolerance, because the owner's
  reference (`research/v2.4.1/16mm_film.png`, measured at 122.0 px/mm off its 7.605 mm pitch) shows a 12.31 × 7.50 mm
  picture and frame lines of 0.09–0.10 mm (7.42 would leave 0.19). The scan's hole is centred on the frame line, as
  is the engine's. The scan crops the film's perforated edge through the holes; the engine draws the film's whole
  width (its canvas rule), so its canvas shows the hole whole and 0.90 mm of rebate outside it.
- **Direction.** The existing rule: the gate's long edge on the picture's long edge. A landscape picture runs Super 8,
  16 mm, 35 mm and 65 mm 5-perf **down** (holes left and/or right) and 15-perf **across**; a portrait picture turns the
  film, as on every format.
- **Sprocket-locked.** The camera's pins hold the frame on the perforations: an even count a frame puts the frame
  line midway between two holes, an odd count centres a hole on the frame, and 16 mm's `at_line` centres its one hole
  on the frame line; plus the camera's registration (camera stream 29: ±0.08 mm Super 8, ±0.04 16 mm, ±0.03
  elsewhere) and this frame's advance (frame stream 30, σ 0.02 / 0.015 / 0.01 mm).
- **The neighbours (Super 8 and 16 mm only).** The same picture exposed again one advance before and after (each
  advance with its own error, frame stream 30): the sliver before the frame shows the picture's far end, the sliver
  after it the near end; halation, the couplers and grain run across the frame line as on film. On 16 mm each
  neighbour's picture is 0.63 mm, 7.0 % of the canvas along (the owner's scan: 5.9 % and 7.3 %). 35 mm, 65 mm 5-perf
  and 15-perf are **single frames** (the owner's decision, 2026-11-12): their neighbours' draws are made,
  their advances reported 0. `spk_overscan_geometry` adds **`"neighbours_mm":[prev, next]`** on every cine gauge
  (`[0, 0]` on a single-frame one) and on no other format — the one place a host learns whether a gauge shows its
  neighbours (the app's `FilmLayout` reads it; it never keeps its own copy of the rule).
- **The camera's scale** (`mech`: 0.25 Super 8, 0.35 16 mm (E), 0.5 35 / 65 mm): the gate family's corner radii, its
  roughness, its penumbra (the gate's gap) and its edges' wobble times `mech`; Super 8 and 16 mm keep no nicks. On a
  gauge smaller than 35 mm, `small = min(1, 2·mech)` (Super 8 0.5, 16 mm 0.7, 1 elsewhere — §21.8's
  `leak_scale(format)`): the fog's width, the spool leaks' sizes, the scan's offsets, a big leak's wobble, a band's
  width, a wash's length and a spot's size, scatter and across wobble.
- **The edge burn (§21.9)** on a cine gauge takes its hole rows from the gauge — with the film edge on (the layout's
  holes) and off (`kCine`'s, where a still format with no layout gets 135's 2.00 / 2.80 mm) — and on a one-row gauge
  only that edge's (slot `P_PERF_ROWS`, read by the kernel's `leak_edge`).
- **Gates.** `auto` = `rounded` on Super 8, `square` on the others; any named family is accepted (its radii scaled).
- **Nothing printed, ever:** `overscan_edge_text` and `overscan_frame_number` are accepted and print nothing; no DX,
  no stripes (a Fujifilm negative included); **a date is ignored** with the film edge on, as on the panoramic
  formats. (With the film edge off the date is the bare frame's, as for every format.) A real 16 mm or 35 mm camera
  negative does carry the maker's latent KEYKODE numbers in its rebate; this engine draws none (a later
  decision, one table row).
- **`overscan_mode = filed` is accepted**, as on `135_sprocket`: the gate and 1.1 mm a side.
- **Refused**, each naming its field, by the existing rules: `overscan_pair` (it needs `135_half`),
  `overscan_perforation = ks65` (it needs a 120 format). Every leak kind draws, film edge on or off.
- **`film_format_mm`** with the film edge on is the gate's long edge, as for every format: 5.79, 12.35, 24.89, 52.63,
  70.41. **There is no small-format working size**: the engine renders a Super 8 or 16 mm frame at the source's own
  resolution, as every format.
- **The kernel** (`overscan.metal`): slots 304–310 — the hole's shape, rows (0 both, 1 t-low, 2 t-high), radius clamp
  and tolerance scale, the neighbours' advances — each 0 on every other format, where every reader keeps today's
  arithmetic (`×1.0` and the old clamp, exactly).
- Check: `engine/tests/cine_edge_checks.py` (every gauge's canvas, gate, holes, rows, pitch, lock, neighbours, nothing
  printed, refusals, the edge burn's rows; 16 mm against the owner's scan; `--base-dylib` byte identity);
  `film_effects_checks.py` (the spot at each gauge's scale, the edge burn on each gauge).

## 25. `extended_dynamic_range` under a film edge — the picture's only (2026-11-16, branch `mac/fullsize-edr-2026-11-16`)

No field is added, renamed or moved; what an existing one does is narrowed. The owner (2026-11-16): with EDR on and a
film edge shown, the clear holes "create bizarre dark spot around the white keyholes … EDR apply to the canvas only,
though with this the blurred edge between canvas and film edge would need extra care".

- **Before:** EDR's print curve (`spk_edr`, the print's last node before encoding, `Pipeline::node_edr`) was laid on
  every pixel of the canvas. Under a film edge the canvas is the film: the rebate was crushed toward black, a clear
  hole printed grey with a light rim and a dark ring at its soft edge, and the edge print moved with them.
- **Now, with `overscan_active` (a film edge shown):** the edge, the holes (135's, `ks65`'s keyholes, a cine gauge's)
  and the edge print print exactly as with `extended_dynamic_range` false; the picture prints with EDR; between them
  the two prints of each pixel are mixed in linear light by a weight that is the picture's presence:
  1. the gate's coverage at that film position — the canvas kernel's own `cov` (its penumbra; a half-frame pair's
     second exposure and a cine gauge's neighbour frames are pictures too) — `spk_overscan_picture_weight`;
  2. blurred by the spread the picture's own edge goes through between gate and print, as variances in quadrature
     (`Pipeline::edr_edge_sigma`): the camera's lens blur, halation's scatter (green's core, and its exponential tail
     as 2λ²), the base's back-reflection (its first bounce, scaled by √`halation_amount` as §16 / RFC-034 scale it)
     and the scanner's blur — 66 µm σ with the film's defaults. Measured without EDR, a 135 and a 645 edge fall from
     90 % to 10 % over 0.12–0.19 mm at every render size, of which the geometric penumbra is 0.02 mm; a weight that
     followed the penumbra alone left a one-pixel step, a line on a bright edge and a seam on a dark one;
  3. times the film's presence after that blur (`film_alpha`: 0 in a hole and past the strip, with the holes'
     measured soft edge — the scan's light through a hole is laid after the scanner's blur, so it is not blurred in).
  Where the weight is 1 (to within 10⁻⁶) the pixel is `spk_edr`'s to the bit; where it is 0 the print is untouched.
  (`spk_edr_weighted`, `overscan.metal`.)
- **Unchanged to the bit:** every render with `extended_dynamic_range` false (with or without a film edge), every
  render without a film edge (EDR on or off: `spk_edr` as before), a scanned film and a Digital Intermediate (EDR
  stands down as before). The Vulkan path has no overscan and is not touched.
- **Cost:** one extra full-canvas three-float plane for the weight and its blur, held inside `node_edr` only, and one
  Gaussian of σ ≈ 66 µm at the render's pitch (IIR above the FIR limit); only on a film-edge render with EDR on.
  Since 2026-12-27 the direct print makes this picture (`ARCHITECTURE.md` §8.11): the weight is made the same way before
  the print's own plane and kept as 16 bits of one channel. "To the bit" above is the nodes', and the check's EDR rows
  hold both prints on them.
- Check: `engine/tests/overscan_checks.py` (EDR under a film edge: the rebate and a hole the print without EDR, the
  gate's middle EDR's to the bit, the mix monotone across the gate's edge; byte identity without a film edge and with
  EDR off), on 135, 120 + `ks65`, 645, Super 8 and 16 mm.

## 26. A region of the frame — `spk_region_plan` and `spk_set_region` (2026-12-22, branch `mac/perf-2026-12-22`)

No wire field is added, renamed or moved, and no existing call changes: with this section's own change every whole render was
byte-identical to the engine before it (the direct passes of 2026-12-23 and 2026-12-27 are other changes, and move it: `ARCHITECTURE.md` §8.6, §8.11). Two calls and one struct (`spk_region`) let a host render what is looked at. At 1:1 a window shows two or
three of a frame's 45 MP, and the zoom rendered all of them.

- **A region session** is `spk_open`/`spk_open_device` on the pixels of a rectangle of the frame (`x, y, width, height`),
  then `spk_set_region`. It renders the `full` tier only, and its result is `keep` alone (`keep_x … keep_height`, in the
  frame): the same rectangle of the whole frame's full render, within 1 code of 65,535. The rectangle holds `keep` and the
  context the wire's blurs reach for; the engine sheds it stage by stage (on the direct passes the last of them develops `keep`
  into the plane the session keeps, but where the grain is a visit of its own). `spk_set_params` and `spk_reprint` act as on any
  session: the negative of `keep` is cached, so a print-side edit reprints it.
- **`spk_region_plan(session, frame_width, frame_height, region, out_json)`** fills the rectangle for a `keep` under the
  session's wire. It renders nothing, and the session may be any one with that wire. `out_json` (caller-freed, may be NULL):
  `halo`, in the frame's pixels.
- **Context** (2026-12-23). A FIR blur (σ < 3 px) is given its radius, exact; a wider Gaussian on its own (a camera's or a
  scanner's blur) 14 σ. A mixture (halation's scatter and bounces, the couplers' diffusion) reads as far as its components'
  *weights* matter, not as far as their σ: each is cut where what is left out is under 1e-5 (of the couplers' density, scaled by
  `dir_couplers_amount`; of the film's exposure, against a neighbour 200 times as bright). Blurs in sequence are summed. At 45 MP
  and 35 mm that opens about 1,100 px a side, where 14 σ for every blur (until 2026-12-23) opened 2,200.
- **The grid.** A wide blur is made on half-size cells of the frame's own grid, so the rectangle's left and top lie on multiples
  of 64 (or at 0): `spk_region_plan` puts them there. A host that makes its own rectangle must keep to it, or the region's wide
  blurs are of other cells than the whole frame's; `spk_set_region` does not check it.
- **The frame's own numbers.** The pitch is the frame's (`frame_width`, `frame_height`), and grain and glare draw by the frame's
  pixel (the nodes' `spk_*_region` kernels; the direct passes by the region's place in the frame), so regions side by side are of one field.
  A light leak and a date back are laid out on the frame and the region shows its part of them; until 2026-12-27 each
  region was given the whole of them. `seed` stands for the draws a whole render takes
  afresh each time: the glare's field, and the grain under a sampler other than `exact` with `grain_seed` 0.
- **Refused**, by plan and by render, `SPK_ERR_USER` and `region: <why>`: `geometry` (any cut, turn or flip of the engine's; a
  host cuts its decode instead), `overscan`, `lens`, `auto_exposure`, `halation_boost_ev`, `halation_headroom`,
  `scene_latitude_split`, `contrast_mask`, `digital_intermediate`, `striped`. Each lays the frame out again or
  reads a statistic of all of it; the host renders the whole frame then. The direct passes of 2026-12-27 take most of these as
  whole frames and widen nothing here: a 1:1 region under a film edge is still refused.
- **场景 layers** (refused until the same day's second round): a region session is handed its set by `spk_set_scene_layers`
  with the whole frame's `frame_to_source`, and reads the masks at the frame's pixel.
- **`spk_set_region` checks that the rectangle holds `keep`, not that it holds its context**: name what a plan filled.
- **How equal** (`engine/tests/region_checks.py`: 20 wires, four places each, one pair sharing an edge; run 2026-12-23): **every
  byte in 18 of them, grain and glare on or off**, Vision3 500T (red until then) and the couplers at twice their strength
  included; a slide in HDR, and a scanner blur past 3 px (cut at 14 σ), move by 1 code of 65,535 at a few pixels. The bar stays 1 code. A small difference stays small since the
  grain is a continuous function of density (`grain_draw.h`); while its counts were Poisson draws, a millionth of a
  density could take another count, and the context had to be 14 σ.
- **Memory**: the source rectangle and `keep`'s negative, in `spk_memory_report` as any session's. Released with the session.
  Since 2026-12-27 also the region's exposure with its halation, from the second develop of the same light on: at most 224 MB, one
  for the engine, not in `table_bytes`; released with the session and under memory pressure.
- The CMake targets (Windows, Linux) refuse the plan.
