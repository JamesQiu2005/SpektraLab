# persisted_2.5.0 — what a 2.5.0 library keeps that 2.4.2 also reads and writes, for `tools/keeps_2_5_0_check.swift`

Files written by the 2.5.0 line's own types and stores (9689b45d, `mac/2.5.0-2026-11-24`) through `writer.swift`,
each with every field 2.5.0 added to a file a 2.4.x build reads and writes back. 2.4.3 opens and saves each one and
must write back every key 2.5.0 wrote, with its value (2.4.2 dropped them: the check is red on its tree).

| file | stands for | what 2.5.0 added in it |
|---|---|---|
| `library.json` | the app library (`LibraryPersistence`), three frames: a 3FR with a develop, a half-frame pair, a frame with nothing new | `cameraCropReadVersion`; in the edits `adjustments.lut`, `decode.lensChromaticAberration`, `params.effects.grainSoftnessUM`; in the pair's decodes `lensChromaticAberration` (the repair layers are in `repairs.json`, which 2.4.x never opens) |
| `variants.json` | a variant's frame, the library's shelf (`LibraryShelf`) | the same, in a variant's frame |
| `frame-edit.json` | an edit written whole: a history step, a clip, a preset's clip | the same, and `repairs` (a layer with two spots, a line, both finds) |
| `pair.spektrapair` | a pair's recipe (`Pairs/<name>.spektrapair`) | `lensChromaticAberration` in both decodes |
| `look-presets.json` | `PresetStore.save` of a clip of every group | what `SettingsClip.transferable` lets a preset keep of the above |
| `export-recipes.json` | `ExportRecipeStore.add` of a print-size recipe beside the built-ins | `size.print` (`width_mm`, `height_mm`, `unit`), `ppi`, `resolution` |
| `clipboard-groups.json` | the defaults' `clipboard.groups` (`ClipboardGroup.remember`) | the groups `lut`, `repair`, `lensCorrection` |
| `settings-recipe.json` | the defaults' `settings.recipe` (`AppSettings.save`: `JSONEncoder().encode(recipe)`) | the print size, `ppi`, `resolution` |

Made with (2026-12-05, Mac mini, Xcode 27.2), from the 2.5.0 line's checkout, read only:

```bash
src=<the 2.5.0 checkout>/app/SpektraLab/Sources; here=app/SpektraLab
swiftc -parse-as-library -o writer250 $src/Model/{Format,Localization,FeatureFlags,FilmParams,FrameEdit,Watermark,LocalLayers,Adjustments,CurveMath,Geometry,FilmEdge,LensEdge,Stock,HalfFramePair,SettingsClipboard,ExportRecipe,LibraryFrame,Sources,DoubleExposure,CameraCrop}.swift \
  $src/Services/{LibraryShelf,LayerShelf,WatermarkShelf,RepairShelf,KeptFileAside,LibraryPersistence,ExportRecipeStore,PresetStore}.swift \
  $here/tools/{selftest_theme_shim,persisted_paths_shim,keeps_2_5_0_shim}.swift $here/tools/persisted_2.5.0/writer.swift
./writer250 --write <empty folder>
```

- **Synthetic.** Paths under `/Volumes/Fixture`, fixed ids but the stores' own (a recipe's id is the store's), nothing
  from anyone's library.
- **Not here**: the files no 2.4.x store names — `repairs.json`, `edit-presets.json`, `LUTs/`, `print-recipes.json`,
  `LensProfiles/camera-defaults.json` — so none reads or writes them (its launch tidy walks `Previews` and
  `WorkingCopies` only).

**Do not regenerate these to make the check pass.** A difference is a 2.5.0 file this build loses something of: fix
the build. `writer.swift` compiles against the 2.5.0 line only, never this tree.
