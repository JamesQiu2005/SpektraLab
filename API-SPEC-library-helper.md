# API Spec — the library helper (`spklib-host`)

| | |
|---|---|
| **Status** | The binary is in the repository, and the 2.0 app embeds and launches it (§9). This document is the contract the 2.0 library work builds against. |
| **Binary** | `vendor/spklib/macos/spklib-host`, `spklib 0.5.2+8a052287db2e (abi 1, schema 4)`, built from [SpektraLab_library `8a052287db2e`](https://github.com/JamesQiu2005/SpektraLab_library/commit/8a052287db2e6d946acd17559cce258e092c1ce8). SHA-256 `ec2d9b9bcd5b3ee95da592555a54526b3e7b5d3656470bffe9fbc49a2b95bbe3`, also in `spklib-host.sha256` beside it. |
| **Platform** | Universal (arm64 + x86_64), macOS 13.0 or later (the app needs 14.0). Stripped, ad-hoc signed. |
| **Source** | [JamesQiu2005/SpektraLab_library](https://github.com/JamesQiu2005/SpektraLab_library) (public, MIT). Built with `./build.sh release` at the pinned commit. |
| **Licence** | MIT (the SDK repository's `LICENSE`). It is a separate program that SpektraLab starts and talks to over pipes; this repository carries the built binary, not its source. |
| **Date** | 2026-10-18; 0.2.0 on 2026-10-23 (the Mac's library data layer, `app/SpektraLab/MAC-LIBRARY-DATA.md`); 0.2.1 on 2026-10-24 (an import into a Capture One mirror is a Recent Imports album, under a row of SpektraLab's); **0.3.0** on 2026-10-24 (`capture_one.copy`, `capture_one.update`, `images.add recent_import_at`, `library.info.copied_from`; schema 3, and a 0.2.x helper refuses a library 0.3.0 has opened); **0.3.1** on 2026-10-25 (`images.remove`, and the kind `pair` for a half-frame pair's `.spektrapair`; schema 3 unchanged, so a 0.3.0 helper still opens the same libraries and calls such a row `other`); **0.4.0** on 2026-11-13 (`variant.delete`, and a variant's own keys in filters and facets, §4; PRD-G, variants). The SDK's `API-SPEC.md` at the pinned commit is authoritative for them |

**2.5.2 contract.** SDK 0.5.2 adds confirmed file moves through macOS Trash and independent
Capture One copies. These methods are additive. Schema 4 and ABI 1 are unchanged.

SDK 0.5.1 adds `rejected` on each variant (list and detail), `clock_offset` on full images,
a `rejected: true` filter matched on the same variant as rating and colour, and the distinct-image
`rejected` facet count. Never issue this filter on an unupgraded library or an older helper.

Probe `sdk.methods` at runtime. Keep confirmed file deletion unavailable on older helpers.
Opening a schema 3 library leaves it at schema 3 until the user approves an upgrade.

SpektraLab 2.0 manages libraries the way Capture One does: catalogs, sessions, albums, folders,
variants, ratings and colour tags. It can also open an existing Capture One catalog. All of that lives
in one helper program. The app starts it, sends it one JSON request per line, and gets one JSON reply
per line. The helper tells the app **where the images are** and keeps **the data around them**. The
app still decodes, renders, caches and exports exactly as it does in 1.x.

## 1. The boundary

| The helper | The app |
|---|---|
| Libraries: SpektraLab catalogs (`<Name>.spkcatalog`) and sessions (`<Name>/<Name>.spksession`) | Decoding, the engine, previews, thumbnails, the display cache, export |
| Images, variants, albums, folders, smart albums, ratings, colour tags, trash flags | Reading EXIF from files; it passes what `ImageDecoder` read to `images.add` |
| SpektraLab's edits: the `Sidecar` JSON, stored per variant, verbatim, with a revision | What the JSON means (`Sidecar.swift` stays the schema's owner) |
| Reading a Capture One catalog, one way, through a snapshot | Anything Capture One renders: its previews, adjustments, styles |
| Validate file identities and use macOS Trash for confirmed moves | Show confirmation, protect linked sources and explain partial failures |

**Capture One is read-only, always.** The helper never opens a Capture One database. It copies the
file to a temporary place, checks that the copy is a complete database, and reads only the copy. It
refuses while Capture One is mid-write. Nothing is written or created inside a `.cocatalog`. There is
no write-back in 2.0. A rating or album the user changes in SpektraLab is SpektraLab's, kept beside
Capture One's value. The worst outcome is "this catalog cannot be read".

## 2. Bundling and launching

**In the bundle.** Copy the binary to `SpektraLab.app/Contents/Helpers/spklib-host` with a Copy Files
build phase:

- Destination: Wrapper, subpath `Contents/Helpers`.
- **Code Sign On Copy** turned on, so the helper carries the app's Developer ID signature and hardened
  runtime. The ad-hoc signature it arrives with is replaced.

The helper needs no entitlements, and the app does not need any to start it: the app is not
sandboxed, and the entitlements file stays empty. `package.sh` already runs
`codesign --verify --deep --strict`, which then covers the helper. Notarising the DMG covers it as
well.

The app's pre-build check (`Tools/check-bundle-resources.sh`) should also verify the binary against
`spklib-host.sha256`, so a stale or edited binary fails the build instead of shipping.

**At run time.** Start the helper the first time anything touches a library, with `Process` and three
pipes:

```
Contents/Helpers/spklib-host --store ~/Library/Application\ Support/SpektraLab/Libraries
```

- **Startup.** The first line it writes is `{"event":"ready","version":"spklib 0.1.0+…","protocol":1}`.
  Then call `sdk.version` and refuse to continue unless `abi == 1`.
- **One helper per app.** Requests are answered in order. Calls that take seconds (`capture_one.link`,
  the first `library.sync`) belong on a background task, not the main actor.
- **Liveness.** `host.ping` is answered at any time between requests.
- **Quitting.** Send `host.shutdown` from `applicationWillTerminate`, and close stdin if it does not
  exit.
- **A crash loses nothing.** Every write is committed before its reply is sent. Restart the helper,
  reopen the library by path to get a new handle, and carry on.
- **stderr** is a log. Forward it to the RFC-016 diagnostics log.

## 3. Protocol

```
→ {"id": 7, "method": "images.list", "params": {"library": "L1", "limit": 200}}
← {"id": 7, "result": {"total": 9657, "offset": 0, "images": [ … ]}}
← {"id": 8, "error": {"code": "read_only", "message": "Capture One's albums are read-only", "data": null}}
```

- Requests and replies are compact JSON, UTF-8, one per line. `id` is echoed back.
- `library.create`, `library.open` and `capture_one.link` return a handle (`"L1"`). Every library
  method takes it as `library`. Opening an open library returns the same handle.
- **Times.** `captured_local` is the camera's wall clock with no zone, `2024-01-08T23:39:04`. Capture
  One stores it that way, and showing it as UTC would be wrong by the shooting place's offset. Every
  other time is UTC (`…Z`).
- **UUIDs** are stable for the life of a library. For rows that came from Capture One they are Capture
  One's own UUIDs.
- **Error codes** the app should handle by name:

| Code | Meaning |
|---|---|
| `not_found` | Missing image, variant, collection, library or folder |
| `invalid_params` | The request is wrong; a bug in the app |
| `read_only` | The target is Capture One's; offer to do it in a SpektraLab album instead |
| `last_variant` | `variant.delete` of an image's last present variant (0.4.0): the image goes by Move to Trash instead |
| `conflict` | `edit.put` was based on an old revision (`data.revision` is the current one), or a different catalog now sits at the linked path |
| `source_busy` | Capture One is writing; try again shortly |
| `unsupported` | A catalog schema the helper cannot read (the message lists what is missing), a Capture One session (probe only in 2.0), or Capture One smart-album criteria |
| `exists` | A library is already at that path |
| `in_use` | Another SpektraLab has this session open |
| `ambiguous` | More than one `.spksession` in a folder |
| `cross_volume` | A session move across disks |
| `io` | SQLite or file-system failure (`data.sqlite`) |
| `internal` | Report it |
| `unknown_method` | The method does not exist |

## 4. Methods

The SDK's own [`API-SPEC.md`](https://github.com/JamesQiu2005/SpektraLab_library/blob/main/API-SPEC.md)
is the authoritative spec. Where this table and that file differ, that file wins and this table is
stale. `sdk.methods` lists the table from the binary itself. *L* means the method takes `library`.

| Method | L | Params | Result |
|---|---|---|---|
| `sdk.version` | | — | `version`, `abi`, `schema`, `capture_one {write_back: false, previews: false}` |
| `capture_one.probe` | | `path` (`.cocatalog`, its `.cocatalogdb`, a session folder or `.cosessiondb`) | `document`, `document_uuid`, `format` (e.g. `16.8.6.25 Pro Mac`), `counts`, `supported`, `reason` |
| `capture_one.link` | | `source`, `path`? | handle, `info`, and a `sync` report. The mirror lives at `<store>/Linked/<document UUID>.spkcatalog`, so a moved catalog finds its library again |
| `capture_one.copy_independent` | | `kind` (catalog or session), `source`, new `path`, `name`?, `mirror` (required for sessions) | handle, `info`, `report` with `images` and `files_copied`. The new library owns its photos and has no update link. |
| `images.move_to_system_trash` | L | `items[] {image, path}` | `removed`, `files_moved`, `refused[] {image, code}`. Requires schema 4. See §5. |
| `library.create` | | `path`, `kind` (`catalog` or `session`), `name`?, `folders`? | handle, `info`. A session gets `Capture/ Selects/ Output/ Trash/` |
| `library.open` / `library.close` | / L | `path` | handle and `info` / `closed` |
| `library.info` | L | — | `uuid`, `kind`, `name`, `path`, `origin {kind, path, document_uuid, format, synced_at, write_back: false}`, `counts` |
| `library.sync` | L | `force`?, `source`? | `{added, updated, unchanged, removed}` per table, or `{skipped: true}` when Capture One has not changed |
| `collections.list` | L | — | `collections[]`: `uuid`, `parent`, `kind`, `name`, `position`, `origin`, `editable`, `image_count`, `folder`. Kinds: `root`, `all_images`, `recent_imports`, `recent_captures`, `trash`, `in_library`, `project`, `group`, `album`, `smart_album`, `folder` |
| `images.list` | L | `collection`?, `recursive`?, `filter`?, `sort` (`captured`, `imported`, `name`, `rating`, `added`), `descending`?, `offset`, `limit`, `check_files`?, `full`?, `include_trashed`? | `total`, `images[]`: `uuid`, `path`, `file_name`, `kind`, `rating`, `color_tag`, `trashed`, `captured_local`, `variants[] {uuid, position, rating, color_tag, edit_revision}`, `exists` |
| `image.get` | L | `image` | the full image, with each variant's SpektraLab and Capture One values (`capture_one.metadata`, `capture_one.geometry` raw), and `albums[]` |
| `images.lookup` | L | `paths[]` | for each path, `{found, match {image, variant}}`, compared in either Unicode normalisation |
| `locations.list` / `location.relink` | L | — / `location`, `path` or `null` | folders with `online` / "locate this folder". The moved prefix is applied to every folder under it |
| `edit.get` | L | `variant` | `revision` (0 = none), `edit` |
| `edit.put` | L | `variant`, `edit` (the Sidecar JSON object), `base_revision` | the new `revision`, or `conflict` |
| `edit.delete` | L | `variant` | `deleted` |
| `meta.set` | L | `variants[]` or `images[]`, `rating` 0–5 or null, `color_tag` 0–7 or null | `updated`. null hands the value back to Capture One |
| `images.trash` | L | `images[]`, `trashed` true, false or null | `updated`. A flag only; no file moves |
| `library.upgrade` | L | — | `schema_version: 4`. Explicit and transactional. Require consent before calling it on schema 3. Linked catalogs refuse it. |
| `library.adjust` | L | `kind` reject or clock, `changes[] {id,from,to}` | SDK 0.5.1. `updated`, `files_moved: false`. Independent schema 4 only. Reject uses variant IDs and 0/1 values. Clock uses image IDs and signed 32-bit cumulative seconds, shifting captured_local by the difference. Stale, unavailable or duplicate targets abort the transaction. Undo swaps from/to. |
| `images.forget_trashed` | L | `images[]` | `removed`, `refused[] {image, code}`, `files_moved: false`. Deduplicated local records, current Trash membership checked inside the transaction. Refusals are `not_found`, `read_only`, `not_trashed`, `identity_unavailable`. Removes records, variants, edits, keywords and memberships. Prune only local import batches emptied by this operation. No filesystem access. |
| `images.remove` | L | `images[]` | `removed`, `refused[] {image, code}`: forgets rows whose file is gone (`file_present` while it is there, `read_only` for Capture One's), with their variants, edits and album places; never a file. The app uses it for a half-frame pair's row once it has deleted the pair's file (0.3.1) |
| `variant.create` | L | `image`, `from_variant`? | `variant`, `position`, `edit_copied`: a second print from one negative. The position is one past the highest left (0.4.0: positions are never renumbered) |
| `variant.delete` | L | `variant` | `{variant, image, deleted: true, files_moved: false}` (0.4.0). See below |
| `images.add` | L | `items[]` (a path, or `{path, metadata}`), `mode` (`reference` or `copy`), `collection`? | `results[] {image, variant, existing, stored_at?, error?}`, `recent_import`? (the import's album; in a Capture One mirror, under a Recent Imports row of SpektraLab's, 0.2.1). Never overwrites |
| `collection.create` / `update` / `delete` / `add` / `remove` | L | `kind`, `name`, `parent`, `criteria` (smart albums use the `images.list` filter), `images[]` | SpektraLab collections only. Capture One's answer `read_only` |
| `images.facets` | L | the `images.list` scope (`collection`, `recursive`, `filter`, `include_trashed`) | `total`, counts per `rating`, `color_tag`, `kind`, `captured {years, months, days, undated}`, `camera`, `lens`, `keyword`, `edited`, `undescribed`; each facet without its own filter keys (0.2.0) |
| `images.describe` | L | `items[] {image, metadata}` | `updated`: what the app read of a file's header, for rows a folder sync added (0.2.0) |
| `folders.add` / `list` / `sync` / `remove` | L | `path`, `recursive`?, `skip[]`? / — / `folder`? / `folder` | a referenced folder kept in step: new files added, moved files keep their row, gone files marked removed, an offline folder untouched; a session's own folder is synced too (0.2.0) |
| `session.folders` | L | — | `folders[] {path, relative_path, role, outside_session, exists, image_count}` |
| `session.scan` | L | — | `{seen, added, missing}`: files that appeared in the session folder |
| `session.move` / `session.restore` | L | `images[]`, `to` (`capture`, `selects`, `output`, `trash` or a relative folder), `on_conflict` (`fail` or `suffix`) | `moved[] {image, from, to}`, `conflicts[]`. Crash-safe, never overwrites |
| `session.trash.plan` / `.commit` | L | — / `removed_paths[]` | the files in the session's Trash / `dropped`, `refused[]` |

Filter keys: `min_rating`, `max_rating`, `ratings[]`, `color_tags[]`, `kinds[]` (`raw`, `raster`,
`movie`, `pair` (0.3.1: a `.spektrapair`), `other`), `text`, `captured_from`, `captured_to` (`YYYY-MM-DD[THH:MM:SS]`), `camera_model`,
`camera_models[]`, `lenses[]`, `keywords[]`, `has_edit`, `described`.

0.2.0 also gives `collections.list` rows a `title` and a `created_at` (a Capture One Recent Imports
album's import time), gives SpektraLab's own catalogs and sessions their fixed rows (root, All Images,
Recent Imports, Trash, In Catalog) with a Recent Imports album per import, and migrates a library to
schema 2 when it is opened: a 0.1.0 helper refuses it afterwards.

**spklib 0.4.0** (schema 3, `abi` 1, additions only; a 0.3.x helper opens the same libraries). PRD-G
(variants, 2026-11-13) is this section's announcement under AGENTS.md's rule.

- `variant.delete {library, variant}` → `{variant, image, deleted: true, files_moved: false}`. Removes that
  variant's row, its edit and its keywords; never a file, never the image; the image's album places stay (they
  are the image's). Errors: `read_only` (one of Capture One's variants, in a mirror), `last_variant` (the
  image's last present variant: use Move to Trash for the image), `not_found`, `invalid_params`.
  - Positions are not renumbered: the other variants keep their `position` and order, and the next present one
    becomes the primary (its rating, colour, sort place, `images.lookup` variant, `meta.set {images}` target).
    Gaps are possible (1, 3). `variant.create` returns one past the highest position left.
  - In a copy, a deleted variant stays deleted at `capture_one.update` (`variants.deleted_in_spektralab`).
- `images.list` / `images.facets` / smart albums: `min_rating`, `max_rating`, `ratings[]`, `color_tags[]` and
  `keywords[]` (any of the words) are a variant's keys: an image matches when one of its present variants
  matches all of them together (4 stars, purple and "portrait" is one variant). An image with no present
  variant is judged as 0 stars, no tag, no keyword.
  - One row per image still; `total` and every count are images. The row's `rating`/`color_tag` and the
    `rating` sort stay the primary's.
  - The `rating`, `color_tag` and `keyword` facets count an image under each value one of its present
    variants has (so they may sum to more than `total`); under the other variant keys' filter, only the
    variants matching it count. `has_edit` tests any variant.
- Reserved: `variant.move {variant, position}` (promote/demote), not implemented.

**What the app does with it** (PRD-G part 1, `app/SpektraLab/MAC-LIBRARY-DATA.md` §2l): a grid cell is a
variant, numbered by its index in `variants[]` ("2 / 3"), never by `position`; everything is keyed by the
variant's `uuid`; after a delete the image is read again (its primary may have changed); no check assumes
the rating, colour or keyword facet counts add up to `total`.

## 5. How the app runs its library on it

The 1.x model, "the folder is the session" (`Import/Library.swift`), with one sidecar per frame in
`Application Support/SpektraLab/Sidecars`, stays as **Open Folder** for frames outside any library.
Everything below is the 2.0 Library.

**Opening a library.**

- *Capture One catalog.* The user picks a `.cocatalog`. Call `capture_one.probe` and show the verdict
  ("16.8 catalog, 10,149 images, supported"), then `capture_one.link`.
- *Own catalog or session.* `library.create` / `library.open`.
- The app remembers the library's path, not the handle.
- On app activation, and when the window comes forward, call `library.sync`. It costs nothing when
  Capture One has not changed. Report `source_busy` quietly and try again on the next activation.

**The library sidebar.** `collections.list` builds the tree. The roles come from `kind`, never from
names (Capture One's are in the UI language: "全部图像", "最近导入"). `editable: false` marks Capture
One's: no rename, no drop target. "New Album" creates a SpektraLab album, which can hold Capture One's
images.

**The browser.**

- `images.list` for the selected collection, paged, sorted by `captured`.
- Thumbnails are the camera's embedded previews, from the app's own `ThumbnailCache.cameraPreviews`,
  keyed by `path`, and never a SpektraLab develop (the grid and the Info rail say "Embedded preview").
  Capture One's `Cache/` is never read.
- `exists: false` (from `check_files`) and `locations.list` drive the offline badge and **Locate
  Folder…**, which calls `location.relink`.
- Ratings and colour tags are `meta.set`. Remove and Put Back use `images.trash`, only for an independent source.
- Hide a local Recent Imports child while its reported unfiltered count is zero. Keep an unknown count,
  user album, Recent Capture or linked source intact. Put Back restores a batch that still has members.
- A half-frame pair is a row too (0.3.1): the app adds its recipe file, `<app support>/Pairs/<name>.spektrapair`, by reference (kind `pair`), and forgets the row with `images.remove` after deleting that file (`app/SpektraLab/MAC-LIBRARY-DATA.md` §2i). The helper never reads the file.
- Filters are the `filter` object; a saved filter is a smart album.

**Opening a frame for editing.**

1. The frame's `path` goes into the existing pipeline unchanged (`FramePipeline`, `ImageDecoder`).
2. `edit.get {variant}`: a `revision > 0` decodes as `Sidecar`.
3. `revision == 0` means this variant has never been edited in the library. Adopt the 1.x sidecar once:
   `Sidecar.load(for: url)` → `edit.put {base_revision: 0}`. The 1.x file stays where it is.
4. Neither means a new frame, as today.

**Saving.** Where 1.x calls `sidecar.save(for:)` (the debounced `scheduleSave()`), the library calls
`edit.put {variant, edit, base_revision}` with the revision it last read, and keeps the returned one.
`conflict` means another window or the CLI saved first. Reload, then reapply or ask. Never retry with
the server's revision blindly; that is the lost update the revision exists to stop.

**Variants.** "New Variant" is `variant.create {image, from_variant}`, the way to keep two prints of
one negative. Each variant has its own edit, rating and tag.

**Adding images.**

- Drag-in or Import calls `images.add`, `reference` by default and `copy` on request. A catalog copies
  into `Originals/yyyy/mm/dd`, a session into `Capture/`.
- Pass the metadata `ImageDecoder` already read (`captured_local`, `width`, `height`, camera, lens,
  exposure). The helper can copy and identify files. The app decodes the pixels.

**Sessions.**

- *Shooting.* While shooting, a folder watcher on `Capture/` triggers `session.scan`.
- *Culling and Empty Trash.* Move to Trash and Put Back call `images.trash`, which only changes
  a flag. In a SpektraLab catalog, session or folder, ask before deleting selected photos or emptying
  Trash. Empty Trash includes all unfiltered pages. Bind confirmation to the source, image UUIDs and
  exact paths. Deduplicate variants and abort a stale request. Check `sdk.methods` and the schema.
  Keep Put Back available with older helpers. Never fall back to `images.forget_trashed` or unlink.
- *System move.* `images.move_to_system_trash` checks the current row, Trash flag, path, volume UUID,
  file number and birth time under a per-image transaction. It asks macOS to move the file to Trash
  before removing the row and its variants and edits. Restoring the file in Finder does not restore
  the deleted edits. A denied move keeps the record. A database error attempts to restore the file
  without overwriting another file. Inspect `refused` even when some moves succeeded. Codes include
  `read_only`, `not_found`, `not_trashed`, `changed`, `identity_unavailable`, `unavailable`, `trash_failed`,
  `record_failed` and `check_trash`. For `check_trash`, inspect the source folder and macOS Trash
  before retrying. For missing legacy identities, inspect the original before Put Back and reflagging.
- *Capture One.* Linked catalogs and sessions cannot delete photos. Explain the restriction in Trash
  and offer `capture_one.copy_independent` to a fresh destination. The catalog uses a read-only snapshot.
  The session takes its source directory and the app's existing folder index as `mirror`. This copies
  photos and local library state without writing to Capture One. Existing `capture_one.copy` catalogs
  retain their update link, and their referenced Capture One originals remain protected.
- *Exports* go to `Output/` by default.
- *One writer.* A session open in another SpektraLab answers `in_use`. Say who has it; do not retry
  in a loop.

**Exporting** is unchanged: the export page reads the edit as today. A library only supplies the
frames and their edits.

## 6. What the app must not do

- **Capture One's folder.** Never pass a path inside a `.cocatalog` or a Capture One session to
  anything that writes. The helper refuses, but the app should not ask.
- **Deleting.** Never delete an image file except through the Trash hand-off in §5.
- **Edit JSON.** Never put anything into `edit` but the `Sidecar` JSON. The helper stores it blindly,
  so a second schema in the same column would be undetectable.
- **Capture One's adjustments.** Never treat `capture_one.geometry` as a SpektraLab crop. Its format
  is unverified, and mapping it is a separate feature.

## 7. Updating the binary

In [`SpektraLab_library`](https://github.com/JamesQiu2005/SpektraLab_library):

1. Run `./build.sh test` with synthetic sources and `python3 tests/system_trash.py` on its disposable
   APFS volume. The optional `SPKLIB_C1_CATALOG` check takes a separate authorized test copy.
2. Run `./build.sh release`. It refuses if the sources have uncommitted changes.
3. Copy `build/release/spklib-host` and `spklib-host.sha256` here.
4. Commit with the version line in the message.

Incompatible changes bump `abi` or `schema` in `sdk.version`. Schemas 1 and 2 migrate to 3
on open as before. Schema 3 remains at 3 until an explicit upgrade. Moving to Trash may store identity
in an optional cache. New libraries use schema 4. Older helpers refuse schema 4.

## 8. What was verified, and what was not

**Verified 2026-10-18:**

- 199 checks against synthetic catalogs built from Capture One 16.8's real schema.
- A full pass over a real 16.8 catalog:
  - 10,149 images and 10,152 variants matched an independent reading of the same database, for path,
    existence, capture time, rating and colour tag.
  - 29 albums and folders had the right counts.
  - A forced resync reported 0 changes.
  - A stat-and-hash census of all 41,342 entries in the package was identical before and after.
- A link of 10k images takes about 0.3 s.
- `tests/host_smoke.swift` drives this binary from Swift exactly as §2 describes: link, page, edit,
  conflict, ping and shutdown.

**Verified 2026-10-18, in the app (§9):**

- The Copy Files phase embeds the helper at `Contents/Helpers/spklib-host`; the bundle passes
  `codesign --verify --deep --strict`, and the embedded helper answers `sdk.version`.
- `LibraryTests` drive the vendored binary from the app's own client: create a catalog and a session,
  add and scan, an edit's round trip (identical `Sidecar`), `conflict`, and `Session` handed a
  library's frames.

**Not verified:**

- The x86_64 half of the binary has not been run, because this Mac has no Rosetta.
- A notarised Developer ID build carrying the helper. `Tools/package.sh` now refuses a helper without
  the hardened runtime, but no release has been made with it.
- Capture One sessions are probe-only until their `.cosessiondb` and `.cos` formats have been checked
  against a real session.

## 9. How the app runs it (2.0)

| Part | Where |
|---|---|
| The process: start on first use, the ready line, `abi`, routing replies by `id`, restart | `Library/LibraryHost.swift` |
| The methods, typed | `Library/LibraryAPI.swift` |
| A library's edits as the editor's settings | `Library/LibrarySettingsStore.swift`, behind `Model/FrameSettingsStore.swift` |
| The Library window's state, and the handoff to the editor | `Library/LibraryModel.swift` |
| The window: rail, grid, Info rail; File menu items | `Library/LibraryWindow.swift`, `LibraryRail.swift`, `LibraryInfoRail.swift`, `LibraryPanels.swift` |
| Embedding and signing | `Tools/gen-project.py` (Copy Files), `Tools/sign-library-helper.sh`, `Tools/check-bundle-resources.sh` (the SHA-256) |

Decisions the app took that this document did not spell out:

- **One seam in `Session`.** Every read and write of a frame's settings goes through a
  `FrameSettingsStore`. A folder's is `SidecarFileStore`, which is the 1.x calls unchanged;
  `Session.open(urls:)` restores it every time. Frames handed over by the Library use
  `LibrarySettingsStore`, which falls back to the sidecar files for anything it does not map (a
  half-frame pair, a file dropped on the strip).
- **`load` returns the truth or nothing.** A library frame is not put on the canvas until its edit has
  arrived, and the store refuses to save over an edit it has not read. Otherwise the frame switch's save
  would write defaults over a real edit.
- **No edit for a photo only looked at.** Opening a RAW fills in its as-shot white balance. A frame whose
  settings differ from a new `Sidecar` only by that is not stored, so `has_edit` and the grid's Print mark
  mean "changed or developed", not "opened".
- **The 1.x sidecar is adopted by reading, never by moving.** `Sidecar.load(for:writes: false)` finds
  it, `edit.put {base_revision: 0}` stores it, and the file beside the photograph stays where it was.
- **The cache is bounded.** At most 256 edits are kept, as encoded bytes; the strip's states and crops
  go to `Session` as they are read.
- **A reset is an edit of no settings.** Film ⋯ → Reset All Settings to the RAW Decode, and the strip's
  reset of a frame off the canvas, `edit.put` an empty `Sidecar`, not "no edit": the revision moves, so
  a 1.x sidecar beside the photograph is not adopted again. The cache holds the empty edit before the
  call returns, because the Film-menu reset reopens the frame at once.
- **Each variant has its own developed picture.** The strip's developed thumbnails
  (`Import/DevelopedThumbnails.swift`, on disk so they outlive the RAM cache) are scoped by
  `FrameSettingsStore.pictureScope`: a folder frame's under its sidecar, a library frame's under its
  variant. The session says which frames are developed, so a library frame never shows the picture of
  a 1.x sidecar that says "developed" about another edit.
- **Undo does not cross stores.** Both histories, the settings' and the grade's, are per frame and are
  dropped when the editor changes store or a library hands frames over, since the same file is other
  settings in each.
- **Capture One's ratings and tags are not edited from the app** (the design's rule 3), though
  `meta.set` would keep a SpektraLab override. A rating key says so.
- **No half-frame pairs and no reordering** from a library's result.
- **Capture One sessions** are probed and stop there. The Library offers the session's Capture folder
  as a plain folder.
- **The Library is its own window.** PRD-v2.0.0 §16 Q2 is still open, and the window's view does not
  depend on its host.
