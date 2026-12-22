# RAW files for the tests

The decode checks go through **every RAW file in this folder**. To test your own camera, drop its files in here
(folders are fine), then:

```bash
cd app/SpektraLab
tools/selftest.sh --only raw_samples_check,libraw_decode_check,lens_profile_selftest
```

`.arw .nef .cr2 .cr3 .raf .rw2 .orf .dng` are read. What you add is ignored by git and stays on your Mac. To test a
folder kept somewhere else, name it: `SPEKTRALAB_RAW_TESTS=/path/to/folder`.

**What is held for any file**, whatever the camera:

- it decodes, with Apple's decoder or with LibRaw, and is not damaged;
- where both read it, the two agree: the frame's size and shape, the right way up, the midtones within 0.5 EV;
- a custom white balance moves it the right way, and the neutral pick answers in range;
- its lens correction resolves to an answer, and the answer is kept.

A file only one decoder reads is listed, not failed. The tighter bars (who corrects the lens, how closely, the black
level) are held only for the cameras and pictures they were measured on (`app/SpektraLab/tools/raw_known_cameras.swift`);
any other camera's reading is printed as `look:` and does not fail the run.

The tables are written to `app/SpektraLab/build/raw-samples-check/raw-samples-check.md` and
`app/SpektraLab/build/libraw-decode-check/libraw-decode-check.md`. If a file fails, please open an issue with its row.

## The files the repository carries

| file | camera | size | what for |
|---|---|---|---|
| `_DSC2663.NEF` | Nikon Z 7II | 45 MP, upright | the in-app checks' large frame |
| `_DSC2704.NEF` | Nikon Z 7II | 45 MP, across | their second frame |
| `R0030032.DNG` | Ricoh GR II | 16 MP | a maker's DNG |
| `TG-7_UWAG0002.ORF` | OM System TG-7 | 12 MP | the quickest; a lens corrected from the file's own parameters |

The Nikon and Ricoh frames are the project's own, there for testing SpektraLab. The TG-7 file is
[raw.pixls.us's](https://raw.pixls.us), [CC0](https://creativecommons.org/publicdomain/zero/1.0/); more cameras' files are
there under the same terms.

The in-app checks always take these four first, so your own files never change which picture they develop.
