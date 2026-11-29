<p align="center">
  <img src="desktop/src-tauri/icons/icon.png" width="160" alt="Develop's icon: red, green and blue light overlapping">
</p>
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/readme/develop-wordmark-dark.svg">
    <img src="docs/readme/develop-wordmark-light.svg" width="340" alt="Develop">
  </picture>
</p>

<p align="center"><b>English</b> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.ja.md">日本語</a> · <a href="README.ko.md">한국어</a> · <a href="README.es.md">Español</a> · <a href="README.de.md">Deutsch</a> · <a href="README.fr.md">Français</a> · <a href="README.pt-BR.md">Português (Brasil)</a></p>

Develop is a film darkroom for Linux and Android. It does not apply a look with curves or LUTs. It simulates what film and paper physically do to light:

1. Light: each pixel of the photo (RAW or JPEG) is converted into a light spectrum.
2. Exposure: that light exposes the film's three emulsion layers, using each layer's measured spectral sensitivity from 380 to 780 nm.
3. Development: each layer's exposure becomes dye density through the film's characteristic curves. DIR couplers model how the layers affect each other, and grain and halation come from the film's own data.
4. Printing: the negative is projected through an enlarger with a colour filter pack onto paper, which has its own sensitivities, curves and dyes, and the print is viewed under a defined light.

The 130 film and paper stocks come from measured profiles, 93 of them rebuilt from manufacturers' published data sheets. Everything runs on the GPU through Vulkan.
Develop is a Linux and Android fork of SpektraLab, whose engine is derived from spektrafilm by Andrea Volpato.

> *"I shoot both mirrorless and film, and I can honestly say the results from Develop look like real
> film. It doesn't paint a film look over a photo with curves and LUTs: it exposes the film's dye layers
> to the scene's light, develops them, and prints the negative onto paper, the way a darkroom does. What
> comes out isn't an imitation of film. It's what that film would have made of the same light."*
> **jegly**, photographer and author of Develop

**Develop is an unofficial Linux fork of [SpektraLab](https://github.com/JamesQiu2005/SpektraLab)**,
whose engine is derived from [spektrafilm](https://github.com/andreavolpato/spektrafilm) by Andrea
Volpato. It is not affiliated with or endorsed by either project. The film model, the measured
profiles and the print and scan model are theirs; Develop is the Linux port and the app built on it.

**On a Mac, iPhone or iPad? Use [SpektraLab](https://github.com/JamesQiu2005/SpektraLab).** Develop is for Linux and
Android; SpektraLab, the app Develop is forked from, is made for Apple's devices.

![Develop on Ubuntu: a street photo on Ilford Delta 100, printed on Ilford Multigrade IV RC](screenshots/develop.png)

## What it does

- **130 film and paper stocks**: colour negative, slide, motion-picture and black-and-white films,
  printed on colour or Multigrade paper, or scanned. Sorted by brand.
- **The whole engine on Vulkan**: every effect the Mac app has renders on Linux, including the film
  edge and date back, lens aberrations and diffusion filters, light leaks, the Digital Intermediate,
  local scene layers and the HDR slide scan.
- **The editor shows what exports**: the picture on screen is the file you get.
- Half-frame pairs, double exposures, HSL, channel mixer, vibrance, watermarks, light leaks, lens
  characters and the film edge, as in SpektraLab's Mac app.
- Export to JPEG, PNG and 16-bit TIFF in sRGB, Display P3, Adobe RGB or ProPhoto.

## How Develop differs from SpektraLab

SpektraLab is a Mac app on Metal. Its repository also has Windows viewers and an engine that builds
on Linux, but on Linux and Windows that engine refused many of the Mac's effects. Develop is a full
Linux editor built on that engine.

**What Develop adds**

| | Develop | SpektraLab |
|---|---|---|
| Linux desktop editor | yes, with a `.deb` and a snap | engine and host only |
| Engine effects on Vulkan (Linux, Windows) | all of them: film edge and date back, Digital Intermediate, scene latitude, contrast mask, lens aberrations and diffusion filters, light leaks, scene layers, HDR slide scan | most of these refused |
| Colour on Vulkan | fixed: a red cast on every Vulkan render since 2.4.0 (a blur mode the Vulkan kernels lacked) | red cast |
| Film and paper stocks | 130, including 93 new film profiles built from manufacturers' published data sheets | 38 |
| Network | none: blocked by a seccomp filter, no update checks | checks for updates |
| Lens correction | lensfun's database, plus "My Lenses" for manual lenses it does not know | on the Mac only |
| Local Layers | graduated, radial and whole-frame masks of exposure and warmth, on the engine's scene layers | (engine feature) |
| Multi-photo layouts | diptychs, triptychs, grids and cinematic stills, with gaps and borders | no |
| Borders | a print border of any grey | no |
| Advanced panel | development contrast, lens and scanner softness, highlight headroom, scanner white and black points | not exposed |

**What SpektraLab has that Develop does not**

- The photo library, Capture One catalogue reading and the Light Table.
- HDR: showing a picture on an HDR screen and exporting HDR (gain-map) files. The engine's HDR slide
  scan is ported, but Linux's web view cannot show HDR.
- Check for Updates. Left out on purpose: Develop has no network access.
- The iPhone and iPad app, and builds for the Mac and Windows.

## How the new film stocks were made

SpektraLab ships spektrafilm's 28 measured profiles and a handful of its own. Develop adds 93 film
profiles, most of them for films discontinued long ago, reverse-engineered from the data sheets their
makers published: Fujifilm's *Professional Data Guide* (2005), Kodak's technical publications for
VISION motion-picture negatives, EKTACHROME, ELITE Chrome and KODACHROME slides and its still
negatives, and Ilford/HARMAN and Fujifilm's black-and-white sheets.

1. **Read the curves off the sheets.** For every film: its spectral sensitivity (how each layer
   responds to each wavelength), its characteristic curves (density against exposure) and its spectral
   dye densities (the colour each dye absorbs). Most sheets are PDFs that store their charts as vector
   paths, so the digitisers in `engine/tools/fujifilm_data_guide/` read the curves straight from those
   paths. Each axis is fitted through the chart's own grid lines and labels, which leaves only the
   publisher's own drawing error. Charts that are only images are traced at 600 dpi.
2. **Turn them into profiles.** The curves go through spektrafilm's own profile factory, then the
   same rules as spektrafilm's shipped profiles. Every fit that depends on the engine (the paper's
   filter pack, the grey ramp, the grain) is run through the engine itself. Where a sheet leaves
   something out (some VISION sheets have no neutral or D-min curve), it is derived from the film's
   own data and the profile's `metadata` says so.
3. **Check the method on films we can compare.** The same chain was run on spektrafilm's own raw data
   for films it already has. Pro 400H, Velvia 100, Vision3 500T, Kodachrome 64 and Ektachrome 100
   come out within ΔE2000 1.0 to 2.1 (mean, on a ColorChecker) of spektrafilm's measured profiles.
   The digitiser also reproduces spektrafilm's raw Kodachrome 64 curves from Kodak's sheet to within
   0.009.

Each profile records its source publication and its fitting errors in its `metadata`, and
`engine/resources_product/NOTICE.md` lists them all. These are reconstructions from published data,
not measurements of real film. They are as close to each film as its maker's sheet allows.

## No network, by design

Develop cannot reach the internet. A seccomp filter installed before anything else starts allows
only local sockets, and the app refuses to run if the filter cannot be put in place. It applies to
the window, its web view and the engine. There are no update checks, telemetry, remote fonts or
accounts. Your photos never leave your machine.

## Branches

| Branch | What it is |
|---|---|
| `main` | Develop for Linux, and the engine every app builds on |
| `camera` | Develop Camera: a film camera for Android, in `camera/` |
| `android` | Develop's editor on Android (beta) |

Each app branch starts from `main`, so engine fixes reach all of them.

## Develop Camera (Android)

A film camera for Android 17 that shoots through Develop's film models. Pick one of Develop's 121 films and see it
live in the viewfinder. Each shot is then developed by the same engine, on the phone's GPU: the film, its paper,
grain, halation and the rest, as in the desktop app.

- Developed from the sensor's RAW data, with the camera's own corrections for each frame.
- Grain, halation, diffusion filters, lens characters, black-and-white filters, push and pull, light leaks, the film
  edge and date back.
- 35 mm, half-frame pairs, XPan, triptychs and multiple exposures, and 120 from 6×4.5 to 6×17.
- Auto with exposure lock, or manual shutter and ISO.
- Asks for the camera permission only and has no network access. Photos go to `DCIM/Develop Camera`.

Tested on a Pixel 11 Pro Fold. Its GPU skipped three of the engine's lens kernels, which made every diffusion
render black; those kernels are fixed on `main`. Build steps are in `camera/BUILD.md`.

## Develop's editor on Android

A port of the Linux editor to Android, on the `android` branch, in beta. It keeps the desktop layout, with a layout
of its own for a phone's narrow screen and fixes for touch. It opens and edits photographs (RAW included) with all
130 films and exports to `Pictures/Develop`. It asks for no permissions and has no network access. Lens correction
is not available on Android yet.

## Install

Download the `.deb` or the snap from the [latest release](https://github.com/jegly/Develop/releases/latest), then install one of them:

```sh
sudo apt install ./Develop_1.1.0_amd64.deb
sudo snap install --dangerous ./develop_1.1.0_amd64.snap
```

The snap needs `--dangerous` because it is installed from a file, not from the Snap Store. Or build it from source (below).

The Android apps are in the same release: `DevelopCamera-…-PQC-signed.apk` and `DevelopAndroid-…-PQC-signed.apk`.
They need Android 17 on a 64-bit Arm phone with Vulkan, and have been tested only on a Pixel 11 Pro Fold.

Develop needs a GPU with a Vulkan driver. It has been developed on Ubuntu 26.04 with Intel graphics
(Mesa). The `.deb` pulls in `libvulkan1`, `liblensfun1`, `liblensfun-data-v1`, `fonts-urw-base35`,
`fonts-liberation-sans-narrow` and `fonts-dejavu-core`. The snap carries its own copies.

## Build

```sh
engine/build-linux.sh                 # the engine and its host, staged in build/host-linux-x64
cd desktop && npm ci
npx tauri build --no-bundle           # the app: desktop/src-tauri/target/release/develop
SPEKTRALAB_BUNDLES=deb node scripts/package.mjs linux    # .deb in desktop/release/linux
sh scripts/build-snap.sh              # snap from that .deb, in desktop/release/snap
```

Building needs a C++20 compiler, CMake, Ninja, the Vulkan headers and `glslangValidator`, Node 22 with
npm, Rust (stable), the WebKitGTK 4.1 development packages Tauri asks for, and `liblensfun-dev` for
lens correction (it builds without it, minus that feature).

## Test

```sh
(cd build/linux && ctest)             # the Vulkan kernels against float64 references
python3 engine/tests/host_smoke.py --host build/host-linux-x64/spektralab-host \
    --resources build/host-linux-x64/engine
(cd desktop && npm run check)         # typecheck, lint, unit tests
(cd desktop/src-tauri && cargo test)  # includes the no-network test
```

Upstream's own engine checks (`engine/tests/*_checks.py`) run against the Linux engine as well.

## Credits and licence

**Develop is based on SpektraLab, whose engine is derived from spektrafilm by Andrea
Volpato (GPL-3.0-or-later).** spektrafilm's 28 measured film and paper profiles and the print LUTs are
used unmodified. The other profiles are built from manufacturers' published data sheets
(`engine/resources_product/NOTICE.md`). Film and paper names are their owners' trademarks; they say
which published data a profile was built from.

| | |
|---|---|
| the app and the engine | GPL-3.0-or-later (`license/LICENSE`) |
| spektrafilm's film and paper profiles, the print LUTs | CC BY-SA 4.0 (`license/SPEKTRAFILM_LICENSE.txt`) |
| lensfun (linked, and its lens database) | LGPL-3.0 / CC BY-SA 3.0 |
| stb_truetype | public domain / MIT |

SpektraLab™ and its icon belong to their owners. Develop uses its own name and icon, as SpektraLab's
licence terms ask of published forks.

## Samples

![A mountain valley: left, the DNG as imported; right, on Kodak Portra 400 printed on Kodak Supra Endura](docs/readme/samples/valley_pixel6pro.jpg)

![A sunset over water: left, the DNG as imported; right, on Kodak Portra 400 printed on Kodak Supra Endura](docs/readme/samples/sunset_pixel8pro.jpg)

Left: the DNG as imported. Right: Kodak Portra 400, printed on Kodak Supra Endura. No further edits were applied.

<sub>Sample photos from [raw.pixls.us](https://raw.pixls.us), public domain ([CC0](https://creativecommons.org/publicdomain/zero/1.0/)): Google Pixel 6 Pro ([#5961](https://raw.pixls.us/getfile.php/5961/nice/Google%20-%20Pixel%206%20Pro%20-%2016bit%20(4:3).dng)) and Google Pixel 8 Pro ([#7751](https://raw.pixls.us/getfile.php/7751/nice/Google%20-%20Pixel%208%20Pro%20-%2016bit%20(4:3).dng)).</sub>
