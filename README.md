# SpektraLab for Windows

**English** · [简体中文](README.zh-CN.md) · [macOS project](https://github.com/JamesQiu2005/SpektraLab/tree/main)

SpektraLab simulates film and photographic paper. The Windows v2 app uses a native Vulkan engine and has Library, Develop and Edit workspaces. A separate library helper stores catalogs and edits.

Download the installer or portable ZIP from [Windows 2.5.0 Beta 1](https://github.com/JamesQiu2005/SpektraLab/releases/tag/spektralab-windows-v2.5.0-beta.1). This test version uses its own application identity and leaves RAW/TIFF associations unchanged. Rendering requires Windows x64, WebView2 and a Vulkan driver. The older [Windows 1.x beta.3](https://github.com/JamesQiu2005/SpektraLab/releases/tag/spektralab-windows-v1.3.4-beta.3) is still available.

### New in Windows 2.5.0 Beta 1

- Search 121 films by name or ISO in Develop. The catalog includes nine papers. Films without documented edge lettering retain the base, perforations and date back. Colour films now use stock-specific grain calibration, so redeveloping an older picture can change its grain strength.
- Edit → Darkroom → Effects adds Grain Softness (0–16 μm). Zero keeps the stock blur. Use the matching Windows host and resources.
- Edit → Adjust → Colour Wheels swaps shadow and highlight tints in one undo step while keeping luminance in place.
- Edit → Adjust adds Vibrance, eight-band HSL and the RGB channel mixer. Sliders use temporary previews up to 1280 pixels on the long edge and refine on release.
- Edit → 3D LUT imports unit-domain 2–65 point .cube tables for the encoded ProPhoto grade. Keep the original files for use on other PCs.
- Edit → Edit Combinations saves selected Develop and Edit groups under a name. When applying to a batch, only the active frame supports Undo.
- Edit → Edit Presets saves Light, Curve, Colour and LUT independently in the local app profile. Applying a preset preserves unselected groups, film and crop.
- Frame → Rating → Advance after rating is off by default. Enable it to step through single selections with 0–5 in Library. Multi-selection stays in place.

### Copy adjustments

Press **Ctrl+Alt+Shift+C**, select **Edit adjustments** and click **Copy**. Select the target photos and press **Ctrl+Shift+V**. This optional group includes contrast, curves, colour wheels and the other Edit adjustments. Leave it unchecked to keep each target's grade. Crop and lens correction stay with each photo.

- `desktop/` contains the Tauri application, the scheduler and the library client. Run `npm ci`, `npm run check` and `npm run build:web` there.
- `engine/` contains the Vulkan host and image pipeline. See [Windows engine build](engine/WINDOWS.md) and [RAW support](RAW-SUPPORT-20261117.md).
- [Installer instructions](desktop/docs/WINDOWS-INSTALLER.md) cover Windows x64 packaging. Pushes and pull requests targeting `Windows_Linux_v2` run the Windows checks. The manual packaging workflow produces test artifacts without publishing a release.
- [Windows first run checklist](desktop/docs/WINDOWS-V2-CHECKLIST.md), [Windows design](desktop/design/windows/README.md), and [library helper protocol](API-SPEC-library-helper.md) describe the implementation and acceptance tests.

## Credits and licence

The film process model, its 28 measured color profiles and the print LUTs are
[spektrafilm](https://github.com/andreavolpato/spektrafilm) by Andrea Volpato;
4 new measured B&W profiles are by Hanze Qiu;
SpektraLab for Windows runs that model in its native C++ Vulkan engine.

| | |
|---|---|
| app and engine | GPL-3.0-or-later |
| film and paper profiles, print LUTs | CC BY-SA 4.0 |

Project and profile notices appear in **About SpektraLab**. Runtime dependency
notices also ship with the packaged files.
