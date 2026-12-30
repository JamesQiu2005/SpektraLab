# Film edge evidence and Neopan 400 review

## R-03 coverage

The baseline at d2fac574 has 121 films. 27 already had printed frame markings on at least one gauge. This audit covers the other 94. The batch adds **20 films on 30 film/gauge pairs**. Ten cover both gauges, ten cover one. That leaves **74 films with no printed designation** and ten with only partial gauge coverage among the 94. The catalogue and the measured profiles are unchanged.

The primary evidence is the manufacturer's strip drawings in the [FUJIFILM Professional Data Guide AF3-207U (2005)](https://asset.fujifilm.com/www/us/files/2020-03/3ab271f46f8d71c7e4c91bcedb7de050/ProfessionalFilmDataGuide.pdf), printed pp. 18–20 and 79, PDF spreads 9–10 and 39. The copy inspected has SHA-256 `64c6455651b9f13f5cd190219e4928d1fdf13ecf33859c4691d830bced8d3d36`. The drawings document the designation and layout. We have no separate scan measuring the dot shape, brightness or registration for each new stock. The interface identifies guide-based layouts separately. No manufacturer drawings or photos are bundled.

- **N** uses the colour negative design on p. 20. On 135 the short designation sits on the upper strip with frame numbers. Arrows and frame marks repeat below. The two colour stripes follow the existing Fujifilm negative family. No DX code is inferred.
- **S** uses the slide designs on pp. 18–19. On 135 the maker and designation sit above, with frame numbers on both edges and half-frame arrows below. Spacing and dot exposure follow the existing Velvia 100 model. The negative family uses X-Tra 400 as its reference.
- On **120** the single-edge pattern on pp. 19–20 is one of two designs. The maker alternates with blank space where an actual lot number would be required. The number and designation follow on the upper edge. Only the matching gauges have been enabled. The 110 entry for S-200 does not establish 120 lettering.
- **D** uses both 120 edges. The RVP, RHPIII and RTPII generation in the guide on p. 19 corresponds to its profiles on pp. 48, 53 and 54. The RVP50 strips cited in the renderer show a different designation and a one-sided design. They supply dot dimensions only. The 400 Professional drawing on p. 79 matches the 135 material on p. 82 by product name, with the 120 version on the same spread. The upper strip carries maker and designation. The lower strip has designation, an outlined arrow pointing right and a number. The guide's drawings are schematic. The regular 41.1 mm pitch, registration, repeated maker and 5×7 face are family approximations. Variable codes are omitted. Automatic numbers stay within 1–19. An explicit frame number retains the existing 1–99 override.
- **K** records findings from the [Kodak KEYKODE ID table](https://www.kodak.com/en/motion/page/keykode-id-table/) and [35 mm structure diagram](https://www.kodak.com/content/products-brochures/Film/post-production-35mm-keycode-diagram.pdf). The product code alone cannot establish a specific roll, year, barcode or registration. The 7294 entry is a different gauge.
- A dash means no printed text on that gauge. Colour stripes can remain on an otherwise unlettered negative. Entries awaiting a strip require an uncropped and attributable example or an equivalent manufacturer diagram for that generation and gauge. Links on film IDs identify [material sources](../engine/resources_product/NOTICE.md) only.

## Photographed strips

**P1 · FP4 Plus 125, 135 only.** [INN SITU, Volker Gerling, Portraits in Motion (2022), PDF p. 47](https://goegl.com/media/1395/_is_innsitu_2022_08_katalog_web_doppelseiten.pdf#page=47) shows both perforation rows. Read the first complete horizontal strip below the leader. The full numbers 2 through 7 span about 1,090 pixels on a page rendered 1,400 pixels wide. The eight-hole pitch is 38 mm. The upper designation ILFORD FP4 PLUS spans about 109 pixels, giving approximately 19 mm, and starts about 7.5 mm before the full number’s centre. Below, each midpoint has a small solid right-pointing wedge followed by the preceding number and A. The scan also shows bars and other digits. Their payload and purpose are unverified, so the renderer leaves those spaces blank. HP5's reversed layout and DX value do not apply.

**P2 · Delta 400 Professional, 120 only.** Rotate [Good Boy press kit (2018), PDF p. 7](https://assets.ctfassets.net/22n7d68fswlw/6h1hK0K4rS6AYkiUIMqssI/59d681e07393c0a2ac967d14af28b62e/goodboy_presskit.pdf#page=7) 90° counterclockwise and use the middle strip. On a page rendered 1,400 pixels tall before rotation, the short side of the images is about 340 pixels. Assuming a 56 mm gate, the upper numbers 7 to 11 have a pitch of roughly 249 pixels or 41 mm. A solid wedge to each number’s right points back towards it. The lower ILFORD DELTA 400 PRO marks span roughly 110 pixels each and repeat after about 412 pixels or 68 mm. Their first visible start lies about 8.5 mm after the centre of 7. The layout keeps these periods independent and skips the intervening four-digit marks. Those five visible numbers accompany three pictures.

The photos support the lettering, side, direction and relative spacing of these two rolls. They do not date the emulsion batch or establish every production run. The two implementations use matching millimetre coordinates, original polygon placement and the existing 5×7 type primitives. Type, registration, edge insets and the neutral 5.3-stop printer exposure borrowed from HP5 are approximations. The number override keeps its existing range. Automatic Delta numbering stays in 1–19. No image, barcode, batch payload or new measured profile is included. The other gauge on both stocks stays unlettered.

Run `bash tools/film_off_check.sh --out build/guide-ilford -- --film-guide-only --film-ilford-only` with an integrated Debug app and the shared runner. This path compares Develop and exported PNGs on both documented gauges and the two opposite-gauge controls. Inspect the files in `build/guide-ilford/run/` for the band, direction and omitted codes. Preview/export agreement cannot prove historical accuracy.

## Audit by film

For the Fujifilm batch the local Develop and PNG export captures are in `app/SpektraLab/build/guide/run/<film-id>-<gauge>-preview.png` and `…-export.png`. The report uses the same keys. The four D cells have their own captures in `app/SpektraLab/build/guide-dual/run/` from `--out build/guide-dual -- --film-guide-only --film-dual-only`. These files are local test output and are excluded from version control. Run the Debug film-off check with `--out build/guide -- --film-guide-only` in the app directory under the shared runner. This uses frame 12 and a fixed camera seed, with grain and glare off. The matched controls are Portra 400 on 135, Superia 1600 on 135, NPL 160 on 135 and Sensia 100 on 120.

| Film ID | 135 | 120 (6×7) | Source and status |
|---|---|---|---|
| [`fujifilm_200`](../engine/resources_product/NOTICE.md#L108) | — | — | Later generation · no transfer from Superia |
| [`fujifilm_400`](../engine/resources_product/NOTICE.md#L109) | — | — | Later generation · no transfer from Superia |
| [`fujifilm_64t_type_ii`](../engine/resources_product/NOTICE.md#L36) | FUJI RTPII | FUJI RTPII | S · D on 120 |
| [`fujifilm_astia_100f`](../engine/resources_product/NOTICE.md#L34) | FUJI RAP100F | FUJI RAP100F | S |
| [`fujifilm_eterna_250`](../engine/resources_product/NOTICE.md#L46) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_eterna_250d`](../engine/resources_product/NOTICE.md#L47) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_eterna_400`](../engine/resources_product/NOTICE.md#L113) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_eterna_500`](../engine/resources_product/NOTICE.md#L114) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_eterna_vivid_160`](../engine/resources_product/NOTICE.md#L112) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_f_64d`](../engine/resources_product/NOTICE.md#L48) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_neopan_1600`](../engine/resources_product/NOTICE.md#L105) | — | — | p. 79 · no verified 1600 lettering for this layout |
| [`fujifilm_neopan_400`](../engine/resources_product/NOTICE.md#L104) | — | FUJI NP400PR | D on 120 · p. 79 shows a separate alternating 135 pattern |
| [`fujifilm_nexia_400`](../engine/resources_product/NOTICE.md#L30) | — | — | APS · no gauge substitution |
| [`fujifilm_nexia_800`](../engine/resources_product/NOTICE.md#L31) | — | — | APS · no gauge substitution |
| [`fujifilm_nexia_a200`](../engine/resources_product/NOTICE.md#L29) | — | — | APS · no gauge substitution |
| [`fujifilm_npl_160`](../engine/resources_product/NOTICE.md#L21) | — | FUJI NPL 160 | N · only the indicated gauge verified |
| [`fujifilm_pro_160c`](../engine/resources_product/NOTICE.md#L20) | PRO 160C | FUJI PRO160C | N |
| [`fujifilm_pro_160s`](../engine/resources_product/NOTICE.md#L19) | PRO 160S | FUJI PRO160S | N |
| [`fujifilm_pro_800z`](../engine/resources_product/NOTICE.md#L22) | 800 | FUJI PRO 800Z | N |
| [`fujifilm_provia_400f`](../engine/resources_product/NOTICE.md#L35) | FUJI RHPIII | FUJI RHPIII | S · D on 120 |
| [`fujifilm_reala_500d`](../engine/resources_product/NOTICE.md#L56) | — | — | Motion picture · generation-specific edge needed |
| [`fujifilm_sensia_100`](../engine/resources_product/NOTICE.md#L37) | FUJI RA | — | S · only the indicated gauge verified |
| [`fujifilm_sensia_200`](../engine/resources_product/NOTICE.md#L38) | FUJI RM | — | S · only the indicated gauge verified |
| [`fujifilm_sensia_400`](../engine/resources_product/NOTICE.md#L39) | FUJI RH | — | S · only the indicated gauge verified |
| [`fujifilm_superia_100`](../engine/resources_product/NOTICE.md#L24) | S-100 | FUJI S-100 | N |
| [`fujifilm_superia_1600`](../engine/resources_product/NOTICE.md#L28) | — | — | p. 20 · designation table and strip differ |
| [`fujifilm_superia_200`](../engine/resources_product/NOTICE.md#L25) | S-200 | — | N · only the indicated gauge verified |
| [`fujifilm_superia_reala`](../engine/resources_product/NOTICE.md#L23) | REALA | FUJI REALA | N |
| [`fujifilm_superia_xtra_800`](../engine/resources_product/NOTICE.md#L27) | S-800 | — | N · only the indicated gauge verified |
| [`fujifilm_true_definition_400`](../engine/resources_product/NOTICE.md#L26) | TD400 | — | N · only the indicated gauge verified |
| [`fujifilm_velvia_100f`](../engine/resources_product/NOTICE.md#L33) | FUJI RVP100F | FUJI RVP100F | S |
| [`fujifilm_velvia_50`](../engine/resources_product/NOTICE.md#L32) | FUJI RVP | FUJI RVP | S · D on 120 |
| [`ilford_delta_100`](../engine/resources_product/NOTICE.md#L94) | — | — | Awaiting a verified strip |
| [`ilford_delta_3200`](../engine/resources_product/NOTICE.md#L96) | — | — | Awaiting a verified strip |
| [`ilford_delta_400`](../engine/resources_product/NOTICE.md#L95) | — | ILFORD DELTA 400 PRO | P2 · 120 photographic approximation |
| [`ilford_fp4_plus_125`](../engine/resources_product/NOTICE.md#L93) | ILFORD FP4 PLUS | — | P1 · 135 photographic approximation |
| [`ilford_ortho_plus_80`](../engine/resources_product/NOTICE.md#L99) | — | — | Awaiting a verified strip |
| [`ilford_pan_f_plus_50`](../engine/resources_product/NOTICE.md#L92) | — | — | Awaiting a verified strip |
| [`ilford_sfx_200`](../engine/resources_product/NOTICE.md#L97) | — | — | Awaiting a verified strip |
| [`ilford_xp2_super_400`](../engine/resources_product/NOTICE.md#L98) | — | — | Awaiting a verified strip |
| [`kodak_double_x_5222`](../engine/resources_product/NOTICE.md#L103) | — | — | K · 5222/KE, product code only |
| [`kodak_ektachrome_100_plus`](../engine/resources_product/NOTICE.md#L60) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_100d_7294`](../engine/resources_product/NOTICE.md#L111) | — | — | K · 7294/EA (16 mm), product code only |
| [`kodak_ektachrome_160t`](../engine/resources_product/NOTICE.md#L64) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_320t`](../engine/resources_product/NOTICE.md#L65) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_400x`](../engine/resources_product/NOTICE.md#L66) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_64`](../engine/resources_product/NOTICE.md#L58) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_64t`](../engine/resources_product/NOTICE.md#L59) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_e100_2`](../engine/resources_product/NOTICE.md#L110) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_e100g`](../engine/resources_product/NOTICE.md#L62) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_e100vs`](../engine/resources_product/NOTICE.md#L61) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_e200`](../engine/resources_product/NOTICE.md#L63) | — | — | Awaiting a verified strip |
| [`kodak_ektachrome_p1600`](../engine/resources_product/NOTICE.md#L67) | — | — | Awaiting a verified strip |
| [`kodak_ektapress_pj100`](../engine/resources_product/NOTICE.md#L75) | — | — | Awaiting a verified strip |
| [`kodak_ektapress_pj800`](../engine/resources_product/NOTICE.md#L76) | — | — | Awaiting a verified strip |
| [`kodak_elite_chrome_200`](../engine/resources_product/NOTICE.md#L71) | — | — | Awaiting a verified strip |
| [`kodak_elite_chrome_400`](../engine/resources_product/NOTICE.md#L68) | — | — | Awaiting a verified strip |
| [`kodak_elite_chrome_extra_color_100`](../engine/resources_product/NOTICE.md#L71) | — | — | Awaiting a verified strip |
| [`kodak_high_definition_200`](../engine/resources_product/NOTICE.md#L89) | — | — | Awaiting a verified strip |
| [`kodak_high_definition_400`](../engine/resources_product/NOTICE.md#L88) | — | — | Awaiting a verified strip |
| [`kodak_kodachrome_200`](../engine/resources_product/NOTICE.md#L70) | — | — | Awaiting a verified strip |
| [`kodak_kodachrome_25`](../engine/resources_product/NOTICE.md#L69) | — | — | Awaiting a verified strip |
| [`kodak_kodachrome_64`](../engine/resources/profiles/kodak_kodachrome_64.json) | — | — | Awaiting a verified strip |
| [`kodak_plus_x_125`](../engine/resources_product/NOTICE.md#L102) | — | — | Awaiting a verified strip |
| [`kodak_portra_100t`](../engine/resources_product/NOTICE.md#L85) | — | — | Awaiting a verified strip |
| [`kodak_pro_100`](../engine/resources_product/NOTICE.md#L77) | — | — | Awaiting a verified strip |
| [`kodak_pro_400mc`](../engine/resources_product/NOTICE.md#L78) | — | — | Awaiting a verified strip |
| [`kodak_pro_image_100`](../engine/resources_product/NOTICE.md#L107) | — | — | Awaiting a verified strip |
| [`kodak_profoto_100`](../engine/resources_product/NOTICE.md#L86) | — | — | Awaiting a verified strip |
| [`kodak_royal_gold_100`](../engine/resources_product/NOTICE.md#L82) | — | — | Awaiting a verified strip |
| [`kodak_royal_gold_200`](../engine/resources_product/NOTICE.md#L83) | — | — | Awaiting a verified strip |
| [`kodak_royal_gold_400`](../engine/resources_product/NOTICE.md#L84) | — | — | Awaiting a verified strip |
| [`kodak_royal_supra_200`](../engine/resources_product/NOTICE.md#L89) | — | — | Awaiting a verified strip |
| [`kodak_royal_supra_400`](../engine/resources_product/NOTICE.md#L81) | — | — | Awaiting a verified strip |
| [`kodak_supra_200`](../engine/resources_product/NOTICE.md#L79) | — | — | Awaiting a verified strip |
| [`kodak_supra_400`](../engine/resources_product/NOTICE.md#L80) | — | — | Awaiting a verified strip |
| [`kodak_tmax_400`](../engine/resources_product/NOTICE.md#L100) | — | — | Awaiting a verified strip |
| [`kodak_tmax_p3200`](../engine/resources_product/NOTICE.md#L101) | — | — | Awaiting a verified strip |
| [`kodak_ultra_color_100uc`](../engine/resources_product/NOTICE.md#L73) | — | — | Awaiting a verified strip |
| [`kodak_ultra_color_400uc`](../engine/resources_product/NOTICE.md#L74) | — | — | Awaiting a verified strip |
| [`kodak_vericolor_iii`](../engine/resources_product/NOTICE.md#L87) | — | — | Awaiting a verified strip |
| [`kodak_verita_200d`](../engine/resources/profiles/kodak_verita_200d.json) | — | — | Motion picture · generation-specific edge needed |
| [`kodak_vision2_100t`](../engine/resources_product/NOTICE.md#L49) | — | — | K · 5212/EM, product code only |
| [`kodak_vision2_200t`](../engine/resources_product/NOTICE.md#L50) | — | — | K · 5217/EL, product code only |
| [`kodak_vision2_250d`](../engine/resources_product/NOTICE.md#L42) | — | — | K · 5205/EQ, product code only |
| [`kodak_vision2_500t`](../engine/resources_product/NOTICE.md#L51) | — | — | K · 5218/EH, product code only |
| [`kodak_vision2_50d`](../engine/resources_product/NOTICE.md#L41) | — | — | K · 5201/EK, product code only |
| [`kodak_vision2_expression_500t`](../engine/resources_product/NOTICE.md#L52) | — | — | K · 5229/EB, product code only |
| [`kodak_vision_200t`](../engine/resources_product/NOTICE.md#L54) | — | — | K · 5274/KZ, product code only |
| [`kodak_vision_250d`](../engine/resources_product/NOTICE.md#L45) | — | — | K · 5246/KI, product code only |
| [`kodak_vision_320t`](../engine/resources_product/NOTICE.md#L44) | — | — | K · 5277/KQ, product code only |
| [`kodak_vision_500t`](../engine/resources_product/NOTICE.md#L43) | — | — | K · 5279/KU, product code only |
| [`kodak_vision_500t_5263`](../engine/resources_product/NOTICE.md#L53) | — | — | K · 5263/EE, product code only |
| [`kodak_vision_800t`](../engine/resources_product/NOTICE.md#L55) | — | — | K · 5289/KR, product code only |

## R-23 · Neopan 400 at EI 800

The same [FUJIFILM guide](https://asset.fujifilm.com/www/us/files/2020-03/3ab271f46f8d71c7e4c91bcedb7de050/ProfessionalFilmDataGuide.pdf) provides a direct reference for the proposed [#214](https://github.com/JamesQiu2005/SpektraLab/pull/214) variant. The D-76 small-tank table is on printed p. 76 (PDF spread 38), one page after the reference in the existing material notice. The 135 graph is on p. 82 (spread 41). For stock D-76 at 20 °C, agitate continuously for the first minute, then five seconds each minute.

| 135 exposure index | Development | Printed average gradient |
|---|---|---|
| 400 | 7 min 30 s | 0.54 |
| 800 | 8 min 45 s | 0.65 |

The middle curve is printed directly. Interpolation between neighbouring development times would discard that measurement. The 120 table calls for 9 min 30 s at EI 800 and the 120 graph's 8 min 45 s curve has gradient 0.64. The two gauges cannot stand in for one another.

The [US site terms, sections 2–3](https://www.fujifilm.com/us/en/terms) give no general redistribution permission for the chart. The [US Copyright Office](https://www.copyright.gov/help/faq/faq-protect.html) distinguishes facts from the way they are expressed. Permission to reproduce a graph and the status of independently derived numerical data are separate questions.

The [proposed numerical profile at 3d4a499b](https://github.com/JamesQiu2005/SpektraLab/blob/3d4a499b479828d85c73ec5d55988aea23a4e2bb/engine/resources_product/profiles/fujifilm_neopan_400_push1.json) attributes the data to SpektraLab and points to the material notice. Its copyright and licence fields match the [standard 400](../engine/resources_product/profiles/fujifilm_neopan_400.json). It describes a direct trace and extrapolated ends, with no independent wedge measurement. Neither the PR discussion nor its notice specifies separate data licence terms. [GitHub terms D.6](https://docs.github.com/en/site-policy/github-terms/github-terms-of-service#6-contributions-under-repository-license) generally place contributions under the repository licence. The [project licence table](../README.md) names GPL for the app and engine and CC BY-SA for the upstream profiles and LUTs. The [project notice](../license/NOTICE.md) and [material notice](../engine/resources_product/NOTICE.md) identify the separate product data and its provenance. They do not explicitly settle the licence applicable to this contributed table. Pending clarification, the catalogue omits the variant. The existing 400 profile is untouched.

An independently cleared 135 profile would need a new ID and a trace of the printed 8 min 45 s curve. Reusing the base spectral sensitivity, grain model and print recipe would be modelling assumptions. EI 800 describes exposure of the ISO 400 material. It does not establish a measured ISO 800 speed. No 1600 pull, scan editor or external binaries are part of this change.
