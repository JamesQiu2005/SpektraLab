# SpektraLab 2.5.0 — the new pages and controls (2026-11-24)

The drawings for what `docs/prd/2026-11-23-2.5.0-bedrock.md` §5 puts in 2.5.0. Each section is one surface: where
it stands, what it holds, its words in both languages, its states, and what it must refuse. `PAGES.md` holds for
all of them (the shared parts, Mac points against scene points, no "…" and no text outside its frame, accent only
for actions and state, selection is the white capsule or the white frame, type never below 11 Mac points), and so
does `design/MAC-LIBRARY-UI.md` for anything in the library or Settings.

**The owner's open decisions, as taken here** (bedrock §4; each is the conservative reading and is cheap to turn):

| | taken as |
|---|---|
| D1 | The Layers "+" stays a plain New Layer button; ~~Repair has its own button beside it (§1)~~ a layer's kind is chosen in the tool row (§15, 2026-12-23). |
| D2 | Grain Softness ships as the control the carry tree has. |
| D4 | A stock card's key carries no repairs, masks or Layer 2. |
| D5 | No digital grain and no new effect. Film simulation off is named and the effects say why they are unavailable (§9). |
| D6 | A LUT declares its encoding when imported (sRGB preselected). It is part of the SDR look: the HDR ratio is taken before it (§7). Not offered in 2.5.0 (§18). |
| D7 | No automatic develop of new photos. Develop with Defaults is always asked for (§5). |
| D8 | No Repair source preview; Repair defers the film render and offers Develop Now (§1). |
| D9 | Scope is bedrock §5: M1, M2 and M3 without digital grain. The spikes are not built. |

Words are given as English / 中文. A sentence that carries a number is written so the number can be any size.

---

## 1. Repair: its own entry, and the canvas while it is open

**Entry.** *Superseded by §15 (2026-12-23): Heal and Clone are tools of the tool row, and the head has no repair disc. As drawn in November:* In the 图层 panel's tool row, immediately after the "+" disc (`layers.add`), a second disc of the same
size and style: SF Symbol `bandage`, label **New Repair Layer / 新建修复图层**, id `layers.repair`. It is enabled
where "+" is. If the frame already has a repair layer the button picks it (the column becomes its page) and makes
no second one where the model holds one; otherwise it makes one, one step of Undo, named as today.

**While a repair layer's page is open, Repair owns the canvas.** A committed mark is saved and drawn as its
outline at once; the film is not developed again for it. The page says so, in the place its status line already
stands, in `Theme.secondaryText`:

- nothing pending: no line.
- marks pending: **3 repairs not developed yet / 3 处修复尚未冲洗**, and at the line's trailing edge a `TextButton`
  **Develop Now / 立即冲洗** (id `repair.develop-now`), which schedules one develop of the latest marks and stays
  in Repair.
- that develop running: the canvas's ordinary progress; the button is disabled.

Leaving the page by any way (its foot back to 胶片, another layer's row, another frame, another mode, Export,
closing the window) schedules **one** develop of the latest marks if any are pending. An export started with
marks pending renders them: the export never reads the deferred picture.

Not in 2.5.0: a view of the healed source before the film (bedrock §2.3, 3b).

---

## 2. Settings › Library / 图库

Settings' **Sources** section becomes **Library / 图库** (symbol `books.vertical`, id
`mac.settings.section.library`), and the sidebar's order follows the window's mode row and then the app's
plumbing: General, Appearance, **Library**, Develop, Export, Watermarks, Storage, Diagnostics. Every way in that
asked for Sources opens it.

```
Library
┌ Catalogs and folders ──────────────────── [New Catalog…] [Open Catalog or Folder…] ┐
│ ▤  Catalog: Travel   (In the Library)                              [Open]  (···)   │
│    SpektraLab catalog · 9,661 images                                               │
│    ~/Pictures/Travel.spkcatalog                                                    │
│    Connected                                                                       │
│    Folders kept in step                                                            │
│      ▢ /Volumes/Travel/2026/Yellowstone                              240 images    │
│      ⚠ /Volumes/Old SSD/Scans                        Not connected   [Locate…]     │
│ ─────────────────────────────────────────────────────────────────────────────────  │
│ ▤  Capture One: Portfolio                                          [Open]  (···)   │
│    Capture One 16.8 · 2,310 images  …                                              │
└ SpektraLab never changes or deletes anything in your folders or in a Capture One … ┘
```

- A row is what Sources' row is today: kind symbol, name, the white **In the Library / 当前图库** capsule on the
  one the library shows, its facts, its whole path (wrapping, selectable), its state.
- Trailing: **Open / 打开** (today's *Show in Library*: selects the source and goes to the library), then the
  `ellipsis.circle` menu, in this order: Open · Show in Finder / 在访达中显示 · Read Again / 重新读取 · (a Capture
  One catalog's Copy to SpektraLab Catalog…, a copy's Update from Capture One) · divider · **Remove from List /
  从列表中移除** (destructive role; nothing on disk is deleted, and the group's footer says so). The same menu on a
  secondary click. The app's own library has no Remove.
- **Folders kept in step** is listed for every catalog or session that has any, not only the one the library
  shows. A folder that is not connected is drawn in `Theme.danger` with **Locate… / 重新定位…** at its trailing
  edge, which opens §3 for that one folder.
- A source that is *Not connected* as a whole keeps Open disabled and says why in its state line.
- *Move to Trash* is not offered in 2.5.0 (the helper cannot yet say what a document owns).
- Folders linked as frames, Copied into SpektraLab and Move into a Catalog stay under it, unchanged.
- `MacSettingsCoverage` and `--settings-check` follow the rename; no item is lost from the page.

---

## 3. Locate Missing Originals / 重新定位缺失原片

**Ways in.** (a) The library grid's and the develop browser's secondary-click menu, when the chosen pictures
include any whose original is missing: **Locate Missing Originals… / 重新定位缺失原片…**, placed directly under
*Show in Finder* or *Info*, whichever the menu has. With none missing the item is absent. (b) Settings › Library's
**Locate…** on a folder (§2).

2.5.0 relinks **by folder**, through the helper's own folder relink. One missing picture is located the same way:
by choosing the folder that holds it now.

A window of its own, with its own traffic lights (the owner, 2026-12-24; a sheet until then), 560 Mac points wide at the
interface scale, as tall as its page; more folders than fit scroll in the list. One ground, the page's (`Theme.background`).
It has no other size and no full screen, so the green button is always grey; the red one is Cancel:

```
Locate Missing Originals
12 of the 30 chosen pictures are missing, from 2 folders.
Choose where each folder is now. Edits, ratings and albums stay with their pictures.
┌──────────────────────────────────────────────────────────────────────────────┐
│ ⚠ /Volumes/Travel/2026/Yellowstone                          [Choose Folder…] │
│   9 chosen · 240 pictures in this folder                                     │
│   Not located                                                                │
│ ──────────────────────────────────────────────────────────────────────────── │
│ ✓ /Volumes/Old SSD/Scans                                          [Change…]  │
│   3 chosen · 18 pictures in this folder                                      │
│   /Volumes/New SSD/Scans · 18 of 18 found                                    │
└──────────────────────────────────────────────────────────────────────────────┘
Relinking a folder relinks every picture in it, not only the chosen ones.
                                                       [Cancel]   [Relink 1 Folder]
```

- One row per missing **folder** (the helper's location), not per picture. Old path whole, wrapping.
- **Choose Folder… / 选择文件夹…** opens Finder's panel. Before anything is written the app looks in the chosen
  folder for the folder's pictures at their own relative paths and says what it found:
  - all there: **18 of 18 found / 找到 18 张，共 18 张**, the row gets its check (`Theme.text`, not accent);
  - some: **16 of 18 found. 2 will stay missing. / 找到 16 张，共 18 张；2 张仍然缺失。** The row can still be relinked;
  - none: **None of this folder's pictures are in the chosen folder. / 所选文件夹中没有这个文件夹的照片。** in
    `Theme.danger`; the row stays *Not located / 尚未定位* and cannot be relinked.
- **Relink N Folders / 重新定位 N 个文件夹** is the primary button, enabled when at least one row is found. Each
  folder is relinked on its own; a row then reads **Relinked / 已重新定位** or the helper's refusal in
  `Theme.danger`, and a folder that failed stays exactly where it was. When every chosen row is done the button
  reads **Done / 完成**. The grid, the browser and the tree are read again from the store.
- Refused before the sheet opens, with the reason in the library's ordinary alert: while an export or an import
  owns the library; a **Capture One** source (**Locate these pictures in Capture One, then choose Read Again. /
  请在 Capture One 中重新定位这些照片，然后选择“重新读取”。**); a folder linked the window's old way goes to its
  existing Reconnect.
- Escape, Cancel and the red button close it and change nothing that was not already relinked. Focus returns to the grid.

---

## 4. The half-frame pair: the picker's scope, and a drop on the empty half

**The picker** (`MacPhotoPicker`, for every Mac way into a pair: Make Half-Frame Pair on one picture, Add Frame
on an empty slot in the pair's panel and in Layers). Under the sheet's header, a `SegmentedSwitch`:

```
Choose the Second Frame                                             ✕
Yellowstone · 240 pictures
[ This Folder | Entire Catalog ]
▢ ▢ ▢ ▣ ▢ ▢ …      (the browser's order; the anchor marked, its neighbours in view)
```

- **This Folder / 当前文件夹**, or **This Collection / 当前集合** when the browser stands in an album, a group or
  an import; **Entire Catalog / 整个目录** (a session: **Entire Session / 整个工作阶段**). From All Images the first
  choice is the anchor picture's own folder. With no usable folder or collection the switch is absent and the
  subtitle names the source.
- The subtitle is the scope's name and its count. The browser's filter and search are **not** applied: the
  scope is the folder, not what happens to be filtered.
- The order is the browser's. The sheet opens scrolled so the anchor's place is in view; the anchor's own cell
  is dimmed, cannot be picked, and is captioned **This picture / 本张照片**.
- A picture never opened in Develop can be picked; its frame is made after the choice, as today.
- Empty scope: **No other pictures in this folder. / 这个文件夹中没有其他照片。** and a `TextButton` **Show Entire
  Catalog / 显示整个目录**.
- Rows are loaded by page as the grid scrolls; nothing is developed to fill the picker.

**The drop.** One picture dragged from the library grid or the develop browser onto a pair's empty half (the
canvas's empty half and the panel's empty slot both take it).

- While a drag that can be taken is over the half: the white `selectionFrame` line (2 pt) round that half and,
  centred in it, **Drop to fill the left half / 拖到此处填入左半格** (right, top, bottom: the slot's own name).
- While a drag that cannot be taken is over it: no frame, and the reason in `Theme.secondaryText`:
  **Drop one picture / 一次拖入一张照片** · **A pair cannot hold a pair or a double exposure / 半格组合不能放入组合或
  多重曝光** · **This picture is not connected / 这张照片未连接** · **From another catalog / 来自其他目录**.
- A filled half takes no drop. The drop fills the slot through the same act as Add Frame: one step of Undo, the
  first picture stays where it was. A cancelled or refused drop changes nothing.
- Add Frame stays, for the keyboard and VoiceOver. The window-wide import drop keeps ignoring a drag that
  started inside the app.

---

## 5. Develop with Defaults / 按默认冲洗

**Ways in.** The library grid's and the develop browser's secondary-click menu: **Develop with Defaults… /
按默认冲洗…**, beside *Develop Preview*. The library's "+" menu has it too, for the folder or the catalog with
nothing chosen.

A sheet, 460 Mac points wide:

```
Develop with Defaults
( ) Chosen pictures                         30
(•) This folder  “Yellowstone”             240
( ) Entire catalog  “Travel”             9,661

Portra 400 on Portra Endura                         Settings › Develop

212 will be developed
 24 already edited: left as they are
  3 not connected: skipped
  1 pair or double exposure: skipped
                                             [Cancel]   [Develop 212]
```

- The scopes are radio rows with their counts at the trailing edge, monospaced digits. **Chosen pictures / 所选
  照片** is first and is the default when anything is chosen; **This folder / 当前文件夹** (or **This collection /
  当前集合**); **Entire catalog / 整个目录** (or session). A scope that does not exist is absent.
- The film and paper line is what Settings › Develop makes a new frame with, resolved once when the sheet opens
  ("Last Used" shown as the pair it means); **Settings › Develop / 设置 › 冲洗** is a `TextButton` to that page.
- The four counts are for the picked scope and are counted off the main actor, page by page; while counting,
  **Counting… / 正在统计…** stands in their place and the primary button is disabled. A count of zero is not shown.
- **Edited** means the person changed something: a frame whose history holds a step of theirs, or that has a
  crop, a mask, a layer or a repair. A frame that exists but was never touched is developed again with the
  defaults only if it has never been developed; one that was developed and not touched is counted with the 212
  only when its preview is missing.
- The primary button carries the number. Nothing eligible: it is disabled and the sheet says **Nothing to
  develop here. / 这里没有需要冲洗的照片。**

**While it runs** the window is free: the selection, the open frame and the canvas are not moved by it, and the
open frame's own develops go first. At the trailing end of the one info strip under the canvas:

```
… _DSC4777.NEF        ◔ Developing 37 of 212   Stop
```

`ProgressRing`, **Developing 37 of 212 / 正在冲洗 37 / 212**, and a `TextButton` **Stop / 停止**. Stop cancels what
has not started and keeps what is done. When it ends the strip reads, until dismissed by a click or the next
batch: **212 developed / 已冲洗 212 张**, or **209 developed · 3 failed / 已冲洗 209 张 · 3 张失败** with a
`TextButton` **Review / 查看**: a popover listing each failed picture's name and reason, and **Try Again / 重试**
for those alone. One batch at a time: the menu item is disabled while one runs, and its title says why
(**Developing… / 正在冲洗…**). A batch does not start during an export, and says so.

---

## 6. Edit Combinations (today's 预设) and Edit's own Presets

**The rename.** What is called 预设 / Presets today is a set of settings across Develop and Edit. It becomes
**Edit Combinations / 编辑组合** everywhere it is named: the actions menu's item, the sheet's title and section,
**Save Combination / 保存组合**, the empty line (**No combinations yet / 还没有编辑组合**), the history step
(**Combination: name / 编辑组合：name**), VoiceOver. Its file, its ids and what it does are untouched, and a
library saved by 2.4.2 opens with every one of them.

**Presets / 预设, in 编辑.** The first section of Edit's column (`AdjustColumn`), above the tools, in the tools'
own folding-section form. It is not a tool: it has no grip and does not move.

```
▾ ▧ Presets                                                    +
   ★ Portra warm                                  ● ● ○ ○     ···
   ★ Soft matte                                   ● ○ ● ○     ···
   ☆ Night blue                                   ○ ● ● ●     ···
▸ ☀ Brightness                                             ↺  ⠿
```

- Header: chevron, symbol `square.stack.3d.up`, **Presets / 预设**, and at the trailing edge **+**
  (**Save Preset / 保存预设**, id `edit.presets.save`). Folded or open is remembered with the column's layout.
- A row: the star (☆ → ★, **Favourite / 收藏**), the name, four small marks for **Light · Curve · Colour · LUT**
  (filled where the preset holds that group; the row's help and VoiceOver say it in words: **Replaces Light and
  Colour / 将替换 亮度 与 色彩**), and `ellipsis` on hover or focus: Rename / 重命名 · **Update with Current Settings
  / 以当前设置更新** · Delete / 删除 (Undo Delete stays offered until the column is left, as combinations do).
- **A click applies it**: only its groups are replaced, the others stay; one step of Undo, named **Preset: name
  / 预设：name**. Return applies the focused row. Favourites stand first, in the order they were starred, then
  the rest by last use.
- Empty: **No presets yet. Set Light, Curve or Colour, then press +. / 还没有预设。调整亮度、曲线或色彩后点按 +。**
- **Save Preset** is a popover from the + (redrawn 2026-12-23), 300 wide on `Theme.sheet`, 16 in from its sides: the
  title; a name field 32 high on `Theme.field`, radius 8, its own hairline for the focus (never the system's ring, a
  capsule over a square field), ready to type in; one card (`Theme.card`, radius 10) with a row of 36 per group, the
  tick box and the name at the left and what the group holds now at the row's end, wrapped between settings and never
  inside one; and two capsules 28 high sharing the foot, Cancel and Save. A group at rest is unticked to begin with.
  Under the card, in `Theme.dim`: **Masks, repairs and crop are not saved. / 蒙版、修复与裁剪不会保存。**
  Save is disabled with no name or no group; a name already used asks **Replace / 替换**.
- A preset made by a newer SpektraLab that this build cannot read is listed, dimmed, with **Made by a newer
  SpektraLab / 由更新版本的 SpektraLab 创建**, cannot be applied, and is never rewritten or dropped.
- A preset that names a LUT the app no longer has shows `exclamationmark.triangle` in `Theme.danger` on its LUT
  mark; applying it applies the other groups and leaves §7's missing state on the LUT.

The LUT group and mark arrive with §7; until then the row has three marks. (2.5.0 ships with three: §18.)

---

## 7. LUTs

> **Not offered in 2.5.0** (§18, 2026-12-23): built and tested behind `FeatureFlags.luts`, which is off. What follows is
> the drawing the code was built to.

**The manager**: the Edit Combinations sheet gains a `SegmentedSwitch` under its title, **Combinations | LUTs /
编辑组合 | LUT**.

```
Edit Combinations
[ Combinations | LUTs ]
┌──────────────────────────────────────────────────────────────┐
│ Kodak 2383 D65                        33 × 33 × 33 · sRGB  ··· │
│ Teal shadows                          65 × 65 × 65 · Display P3 ··· │
└──────────────────────────────────────────────────────────────┘
[Import LUT…]
```

- A row: the name, its size and its declared encoding in `Theme.dim`, and `ellipsis`: Rename / 重命名 ·
  **Encoding / 编码** ▸ (sRGB · Display P3 · Rec. 709, the one in force ticked) · Remove / 移除.
- **Import LUT… / 导入 LUT…** opens Finder's panel for `.cube` files, several at once. Each file is read off the
  main actor and either joins the list or is refused, one line each, in a list that stays until dismissed:
  **Not a 3D LUT / 不是 3D LUT** · **The table is incomplete: 35,000 of 35,937 rows / 表格不完整：35,937 行中只有
  35,000 行** · **Contains a value that is not a number / 包含非数字的值** · **Larger than 65 × 65 × 65 / 超过 65 × 65
  × 65** · **Already imported as “Kodak 2383 D65” / 已导入为“Kodak 2383 D65”** (the same table, whatever its file
  name). An accepted file is copied into the app's own storage; the original is never read again.
- Importing asks once per batch what the tables expect: **These LUTs expect / 这些 LUT 适用于** sRGB (preselected)
  · Display P3 · Rec. 709, with one line under it: **A LUT made for video or for most photo editors expects
  sRGB or Rec. 709. / 为视频或大多数照片编辑软件制作的 LUT 通常适用于 sRGB 或 Rec. 709。** It can be changed per LUT
  afterwards.
- **Remove** asks first and says what it knows: **Used by 2 presets: Portra warm, Night blue. Pictures that use
  it will be drawn without it and will say so. / 有 2 个预设使用它：…。使用它的照片将不再应用它，并会给出提示。** Importing
  the same table again brings every reference back.

**The tool**: a section of Edit's column like the others (it has a grip and moves), `AdjustTool.lut`, symbol
`cube`, title **LUT**.

```
▾ ◻ LUT                                              ●  ↺  ⠿
   (on)  Kodak 2383 D65                                    ▾
   Intensity   ─────────────●───                        80 %
```

- Row 1: `SpkToggle` (on/off, the choice and the intensity kept while off), then a pop-up of the managed LUTs
  by name: **None / 无**, the list, a divider, **Import LUT… / 导入 LUT…**, **Manage LUTs… / 管理 LUT…** (the sheet
  on its LUTs side).
- Row 2: `ValueSlider` **Intensity / 强度**, 0 to 100 %, default 100. Off, None or 0 %: the pass does not run.
- Missing: in place of the pop-up's name, in `Theme.danger`, **Missing: Kodak 2383 D65 / 缺失：Kodak 2383 D65**,
  with `TextButton`s **Import LUT… / 导入 LUT…** and **Remove / 移除**. The picture is drawn without it, on the
  canvas and in an export, and the export's summary line says so.
- With HDR on, one line in `Theme.secondaryText`: **The LUT shapes the standard picture; highlights keep their
  HDR headroom. / LUT 作用于标准画面；高光保留 HDR 余量。**

**What a LUT does to the picture.** It is the last step of Layer 2's colour, after the global adjustments and
before the finished picture's layers (watermarks). Layer 2's values are Display P3 with the sRGB curve; the pass
converts them to the LUT's declared encoding, looks the colour up (trilinear, float), converts back, and mixes
with the unconverted colour by Intensity. A colour the declared encoding cannot hold is clamped for the lookup
and its remainder is added back afterwards, so an identity LUT is the identity for every colour under every
encoding. The same pass, in the same place, on the canvas, in copies and in an export. With HDR on, the gain
is the ratio of the two renditions taken **before** the LUT, and the LUT is applied to the base; if that order
cannot be held exactly, the LUT is not applied to an HDR picture and the section says **Not applied to an HDR
picture / HDR 画面不应用 LUT** instead of the line above.

---

## 8. Export: a print's size, the resolution tag, and Print Layout

### 8.1 The Size page

Two more groups under today's list (Full size, 12 MP, Long edge, Short edge), in the page's own row form:

```
┌──────────────────────────────────────────────────────────────────────┐
│ ✓ Print size                             [ 25.4 ] × [ 20.3 ] [ cm ▾] │
│   Fits inside 25.4 × 20.3 cm at 300 PPI: 3,000 × 2,000 px · 6.0 MP   │
└──────────────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────────────┐
│ Resolution                                            [ 300 ] PPI  ◉ │
│   8,256 × 5,504 px prints 69.9 × 46.6 cm at 300 PPI                  │
└──────────────────────────────────────────────────────────────────────┘
```

- **Print size / 打印尺寸**: two fields and a unit pop-up (**cm / 厘米**, **in / 英寸**). The picture is fitted
  **inside** the two measures, keeping its shape, and the box turns to the picture: 10 × 8 in holds a
  landscape picture at 10 wide and a portrait one at 10 tall. One field left empty leaves that side free. The
  line under it is the result: the size it prints at, the PPI, the pixels and megapixels.
- **Never larger than the original**, as the page already promises. When the measures ask for more pixels than
  the picture has, the file is the original's size and the line says what that means: **The original is
  smaller: 2,400 × 1,600 px prints 25.4 × 16.9 cm at 240 PPI. / 原片较小：2,400 × 1,600 像素在 25.4 × 16.9 厘米下为 240
  PPI。** The tag written is then the 240, so the file still prints at the size asked for. 2.5.0 does not enlarge.
- **Resolution / 分辨率**: a PPI field (72 to 1200, default 300) and its switch. On, the file carries the
  resolution; off, it carries none, as every export before 2.5.0. With Print size chosen the switch is on and
  locked, and the field is the print's PPI. The line says what the chosen size prints at.
- The Size row's summary on the export column: **25.4 × 20.3 cm · 300 PPI**; with a pixel size and the tag on,
  **Long edge 4,096 px · 300 PPI**.
- A recipe saved before 2.5.0 opens as it was: its size, and no tag.

### 8.2 Print Layout / 打印排版

The Mac's Export page gains a `SegmentedSwitch` at the top of its column, **File | Print Layout / 文件 | 打印排版**.
*File* is the page as it is. *Print Layout* keeps the page's shape (the controls in the left column, the preview
at the right, the chosen pictures beside it when there are several) and changes what they hold.

```
┌ column ────────────────────────────┬ preview ───────────────────────────────────┐
│ [ File | Print Layout ]            │                                            │
│ Print recipe  (A4 border)(8×10)(+) │        ┌───────────────────────┐           │
│ Paper         A4            ▾      │        │ ┌ ─ ─ ─ ─ ─ ─ ─ ─ ─ ┐ │           │
│ Orientation   [ Auto | ▯ | ▭ ]     │        │ ╎ ┌───────────────┐ ╎ │           │
│ Margins       T 10  L 10  mm       │        │ ╎ │               │ ╎ │           │
│               B 10  R 10   ⛓       │        │ ╎ │    picture    │ ╎ │           │
│ Photo border  ───●──────   5 mm    │        │ ╎ │               │ ╎ │           │
│ Placement     [ Fit | Fill ]       │        │ ╎ └───────────────┘ ╎ │           │
│ Position      ▫▫▫ / ▫▪▫ / ▫▫▫      │        │ └ ─ ─ ─ ─ ─ ─ ─ ─ ─ ┘ │           │
│ Resolution    300 PPI              │        └───────────────────────┘           │
│ Format · Quality · Colour          │   A4 · 210 × 297 mm · 2,480 × 3,508 px     │
│ Naming · Save to                   │   Picture 180 × 120 mm · 2,126 × 1,417 px  │
│ [ Export 3 Sheets ]                │                          [✓ Show guides]   │
└────────────────────────────────────┴────────────────────────────────────────────┘
```

- **Print recipe / 打印配方**: chips as the Recipe row's, kept in a file of their own; a chip is a whole layout
  (paper, orientation, margins, border, placement, position, PPI). + saves the current one under a name; a
  chip's menu renames, updates and deletes it. Three come with the app: **A4**, **Letter**, **8 × 10 in**, each
  with 10 mm margins and no border.
- **Paper / 纸张**: A5, A4, A3, A3+, Letter, Legal, Tabloid, 4 × 6 in, 5 × 7 in, 8 × 10 in, 11 × 14 in, 13 × 19
  in, and **Custom / 自定义** (two fields and the unit). Sizes are named in their own unit and shown in the unit
  chosen under Margins.
- **Orientation / 方向**: **Auto / 自动** (the sheet turns to the picture), portrait, landscape.
- **Margins / 页边距**: four fields (top, left, bottom, right), the unit pop-up (mm, cm, in), and a link that
  holds the four equal. This is the paper left bare around the cell.
- **Photo border / 照片白边**: a `ValueSlider` and field, 0 to 50 mm: white around the picture, inside the cell.
- **Placement / 放置**: **Fit / 适合** (the whole picture, inside what is left) or **Fill / 填满** (what is left is
  covered; the picture's overflow is cut, and the line under the preview says how much: **Cuts 6 % of the
  picture's width / 裁去画面宽度的 6 %**).
- **Position / 位置**: a 3 × 3 picker: where the picture stands in the cell when it does not fill it (Fit), or
  which part is kept (Fill). Centre to begin with.
- **Resolution**, **Format** (JPEG, TIFF), **Quality**, **Colour**, **Naming**, **Save to**: the File page's own
  rows. A print sheet is always SDR and always carries its profile and its resolution; with an HDR recipe the
  Format row says **A print sheet is written without HDR. / 打印页不写入 HDR。**
- **The preview is the sheet**: white paper on the page's ground with a 1-pt `Theme.rule` edge, the picture as
  the canvas has it (crop, turn, film edge and date back included: `MacShownFrame`). **Show guides / 显示参考线**
  draws the margins as a dashed line in `Theme.dim` and the border's inner edge as a hairline; guides are never
  written. Under the sheet, two lines in `Theme.dim`: the paper, its size and its pixels; the picture's size on
  the paper and its pixels. Preview and file are made from one plan: the same rectangles, rounded once.
- **Never more pixels than the picture has**, here too: when the picture is smaller than its place at the PPI
  asked, it is drawn at its own pixels scaled up on the sheet, and the second line says its real resolution in
  `Theme.danger`: **Picture 180 × 120 mm at 212 PPI: fewer pixels than 300 PPI asks for. / 画面 180 × 120 毫米，212
  PPI：像素少于 300 PPI 所需。** The sheet itself is written at the PPI asked.
- **A layout that cannot be made** blocks the button and keeps every value: **The margins and the border leave
  no room for the picture. / 页边距与白边没有给画面留下空间。**
- The button: **Export Sheet / 导出打印页**, or **Export 3 Sheets / 导出 3 张打印页**: one sheet a picture, in the
  page's order, with the File page's progress, Stop and per-picture lines.

All of a layout is kept in millimetres. One conversion to pixels an export: an edge's place is its millimetres
× PPI ÷ 25.4, rounded, and a width is the difference of two edges, so margins, border and picture always add
up to the sheet.

---

## 9. Film simulation off

The switch that turns film emulation off keeps its place and its meaning and is named for what the picture
then is: its off state reads **No Film Simulation / 无胶片模拟** wherever the pair's name would stand (the info
strip, the stock strips' header, Copy Settings' summary).

**It decides the film's colour, blur and grain, and nothing else** (the owner, 2026-12-23: 应用胶片模拟 on / off 不影响边框
打印，只影响胶片颜色，模糊和颗粒添加是否加入). What prints on the film stays as it is set and stays live: 片边, 日期后背 and
漏光. With the switch off and 片边 on, the picture is the plain digital picture inside a full film edge.

With it off, 胶片与相纸 and 格式 keep every other control where it is, dimmed and not answering, their values kept: the
paper strip, 尺寸, 移除防光晕 and the effects (颗粒 光晕 散射 眩光 成色剂). The film strip answers while 片边, a date or a leak
is on, because the stock decides the print; its cards are then the stock's colour and name, with no picture. One line
stands at the top of each of the two tabs, in `Theme.secondaryText`, with the way back beside it:

**Film simulation is off: no film colour, blur or grain. Film Edge, Date Back and Light Leak still print. / 胶片模拟已关闭：
没有胶片的颜色、模糊和颗粒。片边、日期后背和漏光照常印出。**  `TextButton` **Turn On / 开启**

A **Base watermark** is in the photograph, as with the film on (the owner, 2026-12-23): inside a film edge it is laid on the
digital picture before that goes into its gate, under the leak's light and the gate's edge, in its own colours. With no film
edge the photograph is the whole picture, and Base works as Full image, as before.

White balance, the crop, Repair and everything in 编辑 stay live. No effect is added to a picture with no film.

**A double exposure and a half-frame pair are always the film's**, whatever their edit says (`LibraryFrame.appliesFilm`), so
the switch and the line are not on their pages (the owner, 2026-12-23) and every control of the film's is live. A double saved
with the switch off opens as the film double it was developed as; an agent's `applies_film: false` on one is refused.

A frame switched off before 2.5.0 had its film edge and date put away and its leak not drawn: it opens as it looked, and
turning the film on gives them back.

---

## 10. What a check must be able to see

Every interactive part named above carries an `accessibilityIdentifier` (the ones given, and for the rest
`area.part` in the same manner), so the in-app checks and VoiceOver can reach it; every sheet answers Return
and Escape through `macPageActions`; every new surface that shows the frame has its surface-agreement case
(trap 33) and every new way to change the open frame asks `batchExporting` first (trap 34).

---

## 11. As built (2026-11-25)

Where the build differs from the drawings above. The sections are left as they were drawn; this is what stands in
the app, and why. Found by the builders and by three independent reviews of the round.

**Decisions that came out differently**

- **D6, HDR.** A LUT is **not applied to an HDR picture**, and the tool says so (§7's second line). Every HDR gain in
  this code is computed from the picture after Layer 2 (the canvas rendition, the export's map, a slide's curve);
  taking the ratio before the LUT would need a second Layer 2 rendition on every surface.
- **A LUT is never kept in an Edit Combination**, and neither are a photograph's repairs: 2.4.2 reads
  `look-presets.json` strictly, and one group word it does not know fails the whole file there. A LUT travels in
  Edit's own Presets (its fourth group) and in Copy Settings (its own group).
- **Rec. 709** is taken as sRGB's primaries with a 2.4 power curve.
- **A file LibRaw cannot read** is decoded by Apple's decoder under Apple's keys, and Develop › Decode says so under
  its title. A missing or crashed LibRaw helper is a failure with Try Again, never a silent switch.

**§1 Repair.** The pending line and Develop Now stand in the info strip under the canvas, where the Mac's status line
lives, not on the repair page. Switching to 编辑 with the repair page open develops the pending marks once and Repair
keeps the canvas (the page is the same in both modes). The button never makes a second repair layer.

**§2 Settings › Library.** The capsule reads 当前在图库中. Locate… is drawn only on a kept folder that is not
connected. The library's "+" menu item reads Library Settings. The view's file is still `MacSettingsSources.swift`.

**§3 Locate Missing Originals.** A missing folder inside a missing folder is folded into its parent's row. A missing
picture whose folder is still connected gets a sentence on its row and no Choose Folder… (single-file relink is not
in 2.5.0). From Settings the header reads "A folder of “X” is not connected." Refused before the helper is asked:
none found; the old place or a folder inside it; a folder the catalog already has; a folder gone since it was chosen;
a connected folder. The helper is asked for one location at a time (`all_matching:false`): its default also moves
every folder beside the chosen one. Cancel is still offered beside Done once every row is relinked. Asked for again while its
window is open, the window comes to the front and is about what was asked last. The folder panel is that window's: over the
sheet it was, AppKit held the panel back until the sheet had ended (`MacOpenPanel.present`).

**§4 The pair.** The picker's title in Chinese is 选择第二张照片; a session is 会话 (整个会话). An offline picture in the
picker is captioned "This picture is not connected" and cannot be picked. The drag-over reasons show only over an
empty half.

**§5 Develop with Defaults.** Up to six count lines: the four drawn, and "N already developed: left as they are" and
"N cannot be read: skipped", each with a singular form. "N will be developed" is 将冲洗 N 张. In a narrow strip the
batch's line falls back to "37 of 212"; the rating menus give up their room before Repair's Develop Now is dropped.
*Edited* is `DevelopDefaultsRule`: any history step, an edit that differs from the one the frame was born with (the
engine's own write-backs set aside), or a film or paper that differs from the batch's.

**§6 Presets.** The group words are the app's own 光 / 曲线 / 色彩 (so 将替换 光 与 色彩). "Made by a newer SpektraLab"
is 由较新版本的 SpektraLab 创建. Save Preset says "A preset with this name already exists" and its button reads
Replace. A damaged `edit-presets.json` is set aside beside itself and the store starts again.

**§7 LUTs.** The tool stands at the end of Edit's column, as a new tool does, and only on the Mac. The sheet's switch
reads Combinations | LUTs (编辑组合 | LUT). The encoding question has a one-file title ("This LUT expects"), a second
line ("It can be changed for each LUT afterwards.") and Cancel / Import. Two more refusals: more rows than the size
says, and an empty or infinite domain. Settings › Storage lists the LUTs. With a mask, the masked controls change the
colour first and the LUT then acts on the whole frame. The 1:1 zoom draws the LUT as every other surface does.

**§8.1 Print size.** The tag written when the picture is smaller than the measures ask is the lower **whole** PPI at
which it still fits. One field filled is literally that side. "0" in a field leaves that side free. The Mac's
exporter writes no Digital Intermediate file, so there is no tag there.

**§8.2 Print Layout.** The page always opens on File. The margin fields are the app's `SliderField` (no box); Custom's
two fields have a row of their own; Fill's cut is a third line under the sheet. HEIF is written as JPEG and PNG as
TIFF. A sheet keeps the recipe's Naming with no suffix. Beside the grid the sheet keeps 340 pt and the grid shrinks to
150. A sheet over this Mac's 120 MP is refused, and so is a Fill whose whole scaled picture would pass it: at 600 PPI
on 13 × 19 in that is any picture wider than about 2.3 : 1.

**§9 Film simulation off.** Decode's exposure and curve stay dimmed with the film off: the picture without a film
applies neither, so live they would move nothing. White balance stays live. The strips' header keeps its Film and
Paper titles with the notice just above them. The info strip reads "From the camera's picture · No Film Simulation",
and keeps "No Film Simulation" where the whole line does not fit; with 片边 on, "· Film edge on" stands after it and goes
first.

*The print with the film off (2026-12-23, `Sources/Engine/FilmPlate.swift`).* The engine develops a black frame under the
frame's own wire, so the rebate, edge print, holes and numbers are the film-on render's, moved by no exposure or meter;
Apple's decode is laid through the engine's own gate, and a date's or a leak's light over it, from a second render with
no grain. What is missing against film on is the picture's own light over the gate's edge (its halation, the bevel's
flare), within half a millimetre of the gate: that is the film's blur. A double exposure and a half-frame pair are
developed through the film whatever the switch says, as before. A 45 MP NEF exported in its 135 edge, film on against
off: 7.1 s against 7.1 s, peak footprint 7.2–7.5 GB against 7.1–7.6 GB (1.6 GB with no edge and no film).

**Not built, as planned:** Move to Trash, single-file relink, automatic develop of new photos, a view of the healed
source before the film, digital grain, layered PSD, native printing and PDF.

---

## 12. Repair and Clone (as built, 2026-12-22)

The owner: "Repair and clone masks: both present", and "be careful about the repair and clone mask canvas location
binding work." One repair layer holds both; each spot and stroke carries its kind.

*The page below is as built on 2026-12-22. Since §15 (2026-12-23) Heal | Clone is the tool row's (and, for a picked
repair, the Kind of repair row at the page's foot), and Dust · Scratches is the card's strip; the rest stands.*

```
┌ Heal | Clone ─────────────────────────────┐   修复 | 仿制        layers.page.repair.kind
│ ◌ Dust      ∿ Scratches                   │   除尘 · 除划痕      (a clone: ◌ Spot · ∿ Stroke  圆点 · 笔画)
├───────────────────────────────────────────┤
│ Heal:  Find Automatically, Sensitivity    │   as before; the finder makes heals only
│ Clone: "2 clones", and what to do         │   2 处仿制            layers.page.repair.clones
├───────────────────────────────────────────┤
│ Size     ───●──────  36 px                │   尺寸
│ Feather  ─────●────  50      (clone)      │   羽化                layers.page.repair.feather
│ Opacity  ──────────● 100     (clone)      │   不透明度            layers.page.repair.opacity
├───────────────────────────────────────────┤
│ Show Outlines                          ◉  │
│ [ Choose Source Automatically ]           │   自动选择来源        layers.page.repair.source
│ [ Delete Repair ] [ Delete Layer ]        │   (a heal with no source: Set Source by Hand 手动指定来源)
└───────────────────────────────────────────┘
```

- **The controls are the picked repair's** where one is picked, and the next one's either way. Changing Heal | Clone with
  a repair picked changes that repair: one step.
- **On the canvas**: the picked repair in the accent, its source the same shape in white with a cross, a line between.
  Either is dragged; the repair takes its source with it. With Scratches / Stroke only the two handles move, so a second
  stroke may begin on the first. One step of Undo a drag, written when it lifts. A source over the picture's cut is
  drawn dashed in `Theme.danger` with **Outside the picture / 超出画面** where the pointer has it, and a release there
  changes nothing.
- **The words of the steps**: Add Clone 添加仿制, Delete Clone 删除仿制, Move Repair 移动修复, Move Source 移动来源, Kind of
  Repair 修复方式, Repair Size 修复尺寸, Feather, Opacity.
- **What a clone copies**: the source's pixels in linear light before the film, unblended, through a smooth edge over
  Feather's share of the radius (inwards), at Opacity. Its shift is kept to whole pixels of the photograph.
- **What a repair reads: the frame as repaired so far.** Found repairs first, then those by hand in the order they were
  made (`made`, written with each), layer by layer. A clone from dust already healed copies clean pixels; a heal laid
  over a clone's edge heals it. The order is data, so every size, the canvas and an export read the same.
- **Whether a source may be read is decided in S**, once (`RepairPass.donorFits`): the canvas, a preview and an export
  ask the same function. Until now each decode asked its own pixels, and a source within a preview's pixel of the cut
  could be refused on the canvas and used in the file. A picture cropped over a clone's source afterwards: the clone
  copies nothing, everywhere, and its source is drawn refused. A heal is then filled from its edge, as before.
- **The binding** (`RepairPlacement`): made at every draw and every event from the picture's rect and the view → S matrix;
  what a drag holds between two events is in S. Held by `repair_place_selftest` (12 geometries, 5 viewports) and by
  `repair_check.sh`'s part 3, which clones a marked patch with the pointer and finds it again in the develop, in the files
  and on the screen.
- **While a clone waits for its develop** the page's own picture is drawn from its source in its place. It is a
  placement preview: its grain is the source's print. Not drawn over Edit's adjustments, a watermark or HDR.
- **Pairs and double exposures** take no repair layer, clones included; their photographs keep their own.
- Copy Settings, Edit Combinations and the stock cards treat a clone as they treat a heal.

---

## 13. How the canvas moves (as built, 2026-12-22; the hand and the stops, 2026-12-23)

**What was there.** The window lets no animation into the page (`MainWindowLayout.content`'s `.transaction`, since 2.2.0),
so every zoom asked for by a key or a double click was a cut, whatever `withAnimation` said. With that lifted for a test,
the picture sprang and the overlays stood at the end already: a repair's ring up to 107 screen pixels off its place.

**One clock.** Where the picture is on the canvas is one value, its zoom and offset together (`CanvasViewport`), and one
object moves it (`CanvasClock`), a display frame at a time, along a closed form of time (`CanvasMove`). The picture
(`CanvasPlaced`) and everything over it (`CanvasLaid`) are laid in the same update by the same rect, `shown`. An overlay
is a function of `(shown, area, toS)` and keeps nothing in the view's points from one frame to the next. The mask's
overlay, a picture that cannot be made every frame, is carried with the picture and made again at rest
(`CanvasStir`). Checks read `DevelopCanvas.probe`, which is what is on the screen and says whether it is at rest.

**The rules, once** (`CanvasMotion`):

| What | How |
| --- | --- |
| A key, a double click, a gesture let go | there in 240 ms, from where it is at the speed it has; never past it |
| A mouse wheel's click | zooms: moves the target; the picture follows, home in 180 ms |
| Any scroll begun with Command held | zooms about the pointer, as a wheel's smooth roll does; the momentum after it is not used |
| Two fingers side by side on a trackpad | pan, direct, point for point, both ways; stops at the edges; at the fit, nothing. Let go on the move (150 pt/s and more) it brakes for 200 ms, a twentieth of a second's travel; the system's momentum is not used |
| A trackpad's pinch | zooms, direct, once it is one (5 %); the band at both ends stays; let go, it stays where it is |
| A drag | direct, no momentum; back from past an edge, no further out |
| A new picture in the place of the last | over it in 100 ms; the full size's part 120 ms; another frame 120 ms |
| The "Full size" note, top left | there when a full-size render becomes ready, gone after a second, as the zoom's readout; its progress, wait and failure stay while they are so |
| Reduce Motion | the stops are cuts (a pan or a pinch let go stays where it is), the fades 100 ms at most |

The zoom runs in its logarithm, and the offset is the straight function of the zoom between the two ends: the point under
the pointer stays there all the way, and a zoom home from a corner goes home without a detour.

**The stop** (the owner, 2026-12-23: it "should be more decisive"). The curve is a quartic with an end (`CanvasCurve`): off
quickly, braking all the way, at rest at its time. The spring it was swung 44 points past 100 % and crept: measured in the
running app from the fit to 100 % (9.1x), at rest after 679 ms, now 217; home to the fit, 475, now 217. Where a speed is
more than the way left can take, the time is shorter, so nothing passes its place.

**Whose a gesture is, and what** (`CanvasGesture.swift`, read by `MacScrollMonitor`). Settled once, where it begins: over the
canvas with nothing on it, or not the canvas's to its end, wherever the pointer goes and whatever momentum follows. The
pointer is where the event says it is. (It was where UIKit's hover had last told; a hover that had gone quiet left it over
the picture, and every scroll over the column, the browser and the bar moved the canvas.) A scroll with phases is fingers
and pans; one with none is a wheel and zooms, smooth or in clicks. A utility that turns a wheel into a trackpad's scroll,
phases and all (Mac Mouse Fix), cannot be told from fingers: it pans. For it, and for anyone, **Command held as a scroll
begins makes it a zoom** (the owner, 2026-12-23), from any device, on every picture; Command pressed or let go on the way
changes nothing, as the kind is settled where the scroll begins.

**A pinch or a scroll: one has the picture at a time, and none is refused to its end** (2026-12-24; the owner: the gestures'
recognition is "somewhat true regression"). The monitor reads the pinch itself (`NSEventTypeMagnify`), in AppKit's order
beside the scroll, and hands it to the picture as a zoom's travel; SwiftUI's `MagnifyGesture` is only for a Mac whose monitor
could not be made. `ScrollSorter` settles which has the picture:

| | What it gets |
| --- | --- |
| A pinch | the picture once it has zoomed 5 %, from where the picture is; after a rest with the fingers down, at once |
| One while two fingers pan, or within 250 ms of a pan's end | the picture once the pan is still (120 ms) or over and it has zoomed 10 % since |
| Two fingers that slide while a pinch has the picture | the picture once the pinch is still and they have gone 8 points; at once, if the pinch was under 10 % |
| Either, its beginning or its end not heard | begins with the first event that is; is over after half a second with none, or with the next gesture |

What was wrong: fingers that come down to pinch are first a scroll that `mayBegin`, then is `cancelled`. That was read as a scroll
just ended, so **every ordinary pinch did nothing for its first 8 %**; a scroll whose end was lost did it to all that followed;
a pinch begun in a pan was dead until the fingers were up. Only a scroll that has moved the picture, just now, makes one wait.

**5 %** (2026-12-24; it was 0.4 % for a day, and too sensitive under the owner's hand). Apple's guide says the driver decides
the gesture, that a scroll once begun is one to its end, and that one touch may hold several gestures after another; it gives
no number. The driver tells of a magnification for any spread of two fingers, so apps wait: Chrome for ×1.5, Firefox for 1/32
inch to leave a pan. A pinch has no momentum in AppKit, and none here now. A drag under way keeps the picture from a pinch.

**What AppKit merges away.** While the main thread is busy AppKit merges the scroll events that wait, their beginning and end with
them. Of 29 scrolls recorded from the owner's hand (2026-12-24) and played back into the app, 21 lost their end; the momentum after
each was then taken for a mouse's own and zoomed the picture. So a momentum within 0.3 s of a scroll's last event is that scroll's,
its end heard or not, and a movement with no scroll under way begins one.

**On the way.** A pinch or a smooth roll keeps the picture inside its bounds all the way, not only when it ends: out from a
corner it does not go off to a side and jump home. Two fingers that pan while a zoom is on its way have the picture at once
(`CanvasClock.carry`): the zoom goes on, and lands as far on as they went. They were dropped until it had landed.

**The same on every picture.** The crop page: two fingers carry the crop as a drag inside it does, the wheel sizes it. Under
a film edge and in the film-edge flow: they move the picture under the gate, the wheel enlarges it. The Light Table: they
pan the table while it is zoomed, over a film too. A pinch does as the wheel does, on each. None of these runs on after the fingers.

**Zoom In and Zoom Out** go by stops: the fit, then 25, 33, 50, 67, 100 and 200 % of the original's pixels. **200 % is
the largest zoom, by any gesture** (the owner, 2026-12-23; it was three times the fit or 100 %, whichever was more); a
picture past that at its fit does not zoom. A key zooms about the pointer where it is over the picture. The readout (a dark capsule at the canvas's
foot, "Fit" or a percentage) is there while the zoom changes and a second after. Actual Size is now 100 % also where that
is less than one and a half times the fit.

**A cut where the eye compares**: the original, Compare, a slider on the move, a watermark's row picked, a step of the
history. Another frame's picture waits for its own pixels under the last one's (`CanvasHandover`).

**A rail** (the column, the browser) is the one motion the window lets into the page (`Transaction.railMoves`). The canvas
is handed its size frame by frame of it, so picture and rail are one movement. The browser's width goes in the same
transaction: told a turn later, it made the picture jump first.

**Space** shows the original, as before. Held over a picture whose own drag is a tool's, a drag pans, and the develop is
back under the hand as it begins.

**The Light Table** zooms on the same two curves, a wheel's clicks as one zoom. It has no named stops: its scale is the
film's millimetres.

**Not built:** arrow keys to nudge the picture (← and → are the previous and next photo).

---

## 14. Performance: what a person waits for (as built, 2026-12-22)

Measured on an M3 Max with a 45 MP NEF, Release, old and new rule in one binary, interleaved (`tools/perf_check.sh`).

**A held slider develops under the hand.** Its value goes to the picture while it is held and to the edit once, at the
lift: one develop in flight, the newest value next. (Until then a drag of Film Exposure showed no picture until the lift.)

**And its pictures do not go through SwiftUI** (2026-12-23). With the engine at 2–10 ms a picture the page still showed
one every 30 ms: each was published, and an update of the window's view graph is 15–25 ms of the main thread. Now the
canvas's layer is handed each picture's surface as it lands (`OpenFrameSession.present`, `GlassView.present`), and the page
is told of the last one at the lift. The column and the histogram follow ten times a second (a slider draws its own knob
and number), and a held slider's jobs are not the status line's. With Edit's layer on the picture, its pass is handed the
picture instead; HDR and a gamut proof publish as before. **A press wakes the GPU** (`SpkEngine.wake`): after a rest its
first picture takes 30–65 ms, so the open frame is drawn once, and dropped, while the hand has not moved yet.

A 45 MP NEF, an optimised build with the checks in, a drag of 1.6 s, load 5–12:

| | pictures | median gap | first picture |
| --- | --- | --- | --- |
| Film Exposure, before → now | 47 → 78–89 | 32 → 17 ms | 148 → 90–134 ms; 46–51 where the button is down 80 ms before it moves |
| Print Brightness, before → now | 50 → 115–124 | 30 → 11.6 ms | 105–115 → 32–41 ms; 18–20 |

What is left of a film-side picture's 17 ms is the engine's 9, the output transform's 3.5 and the turns between threads. A crop, a film edge, a decode setting, a pair or a double still waits for the rest.

**A page's picture is drawn from where the GPU wrote it.** The develop, its HDR rendition and the zoom's detail are
written into an IOSurface, and the page's layer is handed the surface (`GlassPicture`), where a CGImage is copied at the
commit with the main thread waiting. Edit's live picture is still copied.

**At 100 % the engine renders what is on screen.** The part shown and 14 σ of context for the film's blurs (API-SPEC
§26), within one code of the whole render there for the same grain, but for a rare pixel whose grain count turns on
float32's last bit. (A whole render draws its own grain each time; the zoom's is one.) Once the canvas and the queue rest, the part is made again with half
a window more on each side (16 MP at most). A pan within it is a redraw, asked at once and while the hand moves; a print
edit prints that whole picture again. Down to a quarter of its pixels the frame is rendered this way.

**修复 and the scene layers are on the part.** `PartHealer` decodes the part and what its repairs read outside it, and
`RepairPass` heals there in the frame's own pixels, earlier repairs they read from included. The engine reads a layer's
mask at the frame's pixel. A decode that is resampled (a lens corrected, a crop straightened) is made in the whole decode's
own bands and cut from them: made as a rectangle of its own its last bits differ.

**The whole frame is still rendered** for: a base watermark, a film edge, the lens effects, auto exposure, a print contrast
mask, highlight boost, the stocks whose halation has a headroom, a pair or a double, the film off, and LibRaw. A render
already on disk is used first. A zoom writes no
full render any more, so an export after one is rendered, not read back, and the neighbours are not rendered at full size.

**The RAW is held open with them** (`FrameDecoder.open`, 2026-12-23): opening and unpacking it was 75–95 ms of every part. The
pans' margin is decoded in 250 ms where it took 344, and 50 % in 343 where it took 455; the first part as before, 335. The
rest of a part's decode is a lens-corrected RAW's whole bands, which it is cut from to be the whole decode's to the bit.

**The part and its source are held while the zoom is, and 10 s after.** They go when the page closes, when a full-size job
starts, and when a waiting job needs memory. The engine's idle buffers are given back with the wide part, or at rest where
none follows.

**The next frame's decode is made while the page rests.** The frames beside the one in Develop: +1 and −1, or +1 alone on
16 GB or less. One at a time, with the queue idle and room on the Mac, given up between two bands when anything is asked.
Nothing is developed. What stays is the RAW's proxy on disk, 22–31 MB, under the working copies' limit in Settings › Storage.

**A page hears the last value** (`Follows.swift`, 2026-12-23). SwiftUI drops an `onChange` or a `task(id:)` whose value
changes twice inside one display frame. Two fast steps along the strip left the page on the first one's frame, and ten fast
taps in Edit an older picture's HDR rendition on the canvas, until something else moved. The page's frame, the canvas's
pictures and sizes and the cards' edit are taken as the body is made and acted on in the next turn, only while the view is
still there.

---

## 15. The Layers panel: + and −, and one row of tools (2026-12-23)

The owner, of the panel as 2.5.0 had it (five discs in the head, the tools floating at the right of a row of their
own, Heal | Clone and Dust · Scratches under the card): "The current look is very janky, and we need to move to + −
only adds new layer, and we select brush type, repair or clone mask, and they should be laid out together to the right
of brush, and to the left of 渐变". This section supersedes §1's **Entry**, §12's drawing of the repair page, decision
D1, and MASKS-SPEC §2's head and tool row.

```
┌──────────────────────────────────────────────┐
│ ▾ 图层                                  ⊕ ⊖ │  head: + New Layer, − Delete Layer, nothing else
│ ( ▣ 主体 )( ▨ 背景 )( ● 人 ⌄ )          (✍) │  makers: a whole layer at a click; ✍ Add Watermark (a menu)
│ (🖌  ✚  ⧉  ▭  ◉ ┊ ◇)           ( ⚙ 大小 120 ⌄ )│  tools: brush, heal, clone, linear, radial ┊ eraser; the lit brush's chip
│    ▦  胶片                                   │
│ ◉  ▣  修复 1                          12  ⋯ │  the picked row: the white capsule, its menu at its end
│ ◉  ■  图层 1                          场景   │
│ ──────────────────────────────────────────── │
│ (     除尘     |     除划痕     )            │  the picked layer's own strip (here a repair layer's)
└──────────────────────────────────────────────┘
```

**One grid, one size, one selection.** Everything in the card's body is 28 high and a capsule, 14 from the card's
sides and 8 apart; a button is `Theme.card`, and what is chosen (the picked row, the lit tool, the side of a two-way)
is the white capsule with `onSelection` ink, the design system's one selection. The accent is not a selection, so the
lit tool is no longer accent. The head's two discs are 22, the head's own accessory size, their right edge on the
grid. Rows are 30 with a 28 capsule that reaches 8 past the grid on each side, so a row's eye stands on it.

**The head** is the chevron, 图层, and **+** (`layers.add`, New Layer / 新建图层 / 新規レイヤー) and **−**
(`layers.remove`, Delete Layer / 删除图层 / レイヤーを削除). Folded it is the title and its words, as before. On a pair
or a double exposure neither disc is drawn: no layer can be added there, and the foot's line says so.

- **+ makes an empty layer** (图层 n, in the stage of the mode in front, one step: New Layer), picked. If no mask tool
  is lit the **brush is lit**, so the pointer already paints on it; a lit gradient or eraser is kept.
- **− removes the picked row** (a mask layer, a repair layer or a watermark; one step). With 胶片 picked it is at 0.38.

**The makers** (主体 · 背景 · 人) stay above the tools: each makes a whole layer from what the app finds, and none of
them is something the pointer holds. They are three capsule buttons, equal shares of the row wherever each word fits its share (in the
narrowest column English's Background takes a little from the other two: nothing is cut); at the row's end, apart from
them, a 28 disc with the signature glyph is **Add Watermark / 添加水印 / 透かしを追加** (`layers.watermark.add`): the library's
marks and Manage Watermarks…, as the head's disc was. A watermark is also "a layer made for you", so it stands with
the makers and not in the head.

**The tools** are one track at the row's leading end, in this order: **Brush · Heal · Clone · Linear Gradient ·
Radial Gradient ┊ Eraser** (画笔 · 修复 · 仿制 · 线性渐变 · 径向渐变 ┊ 橡皮; ブラシ · 修復 · コピー · 線形グラデーション ·
円形グラデーション ┊ 消しゴム), ids `layers.tool.brush|repair|clone|linear|radial|eraser`. A cell is 34 × 28, the lit one
a white capsule inside the track. One tool is lit or none; a click lights a tool and a second click puts it down.
**The lit tool is what the pointer does on the picture, and it always agrees with the picked row**:

| pressed | the picked row | what happens |
|---|---|---|
| Brush, a gradient | 胶片, a watermark, a mask layer | lit. With a mask layer picked the stroke joins its mask; otherwise the first stroke makes a layer (as before). |
| Brush, a gradient, Eraser | a repair layer | the pick moves to 胶片 and the tool is lit: a repair layer is never painted on. |
| Eraser | anything but a mask layer | at 0.38, no click: it has nothing to take from (it was lit and dead). |
| Heal or Clone | a repair layer | the kind of the **next** repair. A picked repair of the other kind is let go, never changed. |
| Heal or Clone | an **untouched empty layer** (what + just made: no mask, no adjustment, its own name) | that layer **becomes** a repair layer: one step, New Repair Layer; Undo gives the empty layer back. This is the owner's "+ then choose repair or clone". |
| Heal or Clone | 胶片, a watermark, a mask layer that holds anything | that layer is left exactly as it is. The photograph's newest repair layer is picked, or with none one is made (one step) and picked. |
| the lit Heal or Clone again | a repair layer | put down: the pick goes back to 胶片 (and Repair gives the canvas back, with its one develop). |

So no press is a dead end, and no layer that holds anything changes its kind. Picking a repair layer's row (a click,
↑ ↓) puts a lit mask tool down, and lights Heal or Clone, whichever the next repair is; `B` and `E` with a repair layer
picked move the pick to 胶片 as the click does. Esc and the other keys are unchanged.

At the row's trailing end, the lit tool's **chip** (`layers.tool.pill`): the brush's and the eraser's size, a click
opens Size · Hardness · Flow as before. Where 组合蒙版 lit a tool with another join the chip's glyph is the join's (＋ −
◐) and its words say it; with no room the words give way before the number does. Heal and Clone have no chip: their
values are on the layer's page.

**A row** is the same in every kind: the eye's slot (20), the thumbnail (30 × 20), the name, what trails it, and on
the picked row, last, **⋯** (`layers.menu`, Layer actions / 图层操作 / レイヤーの操作): the row's own menu, the one a
secondary click opens on any row. 胶片 on a single photograph has no menu and no ⋯. The selection is one capsule and
the hover one tint for all four kinds of row (they were radius 6 and 14, and two hovers).

**The picked layer's own strip**, under the rows and a hairline, holds only what is that layer's, and is not drawn at
all for a layer that has none (it used to stand greyed):

- a mask layer: 不透明度, then 组合蒙版 · 完善蒙版… (as before);
- a repair layer: one two-way, **Dust | Scratches** (除尘 | 除划痕; ゴミ取り | 傷消し) with Heal lit, **Spot | Stroke**
  (圆点 | 笔画; スポット | ストローク) with Clone lit (`layers.page.repair.tool`): what a click or a drag lays;
- 胶片, a watermark: nothing.

The card's height follows: 140 with 胶片 picked whatever the layers (+ 30 a row), 84.5 more with a mask layer picked,
40.5 more with a repair layer picked. The rows never move for it: the strip is under them.

**The repair layer's page**, under the card, is what is left: values, no tools. In order: with Heal, **Find
Automatically** (自动查找 / 自動検出) with its Sensitivity and its count (it finds what the strip's two-way says); with
Clone, the count and what to do; Size, and a clone's Feather and Opacity; Show Outlines; then, **only while a repair is
picked on the picture**, that repair's own block: **Kind of repair** (修复的方式 / 修復の種類) Heal | Clone
(`layers.page.repair.kind`: this is where a picked repair changes its kind, one step, and the tool follows it), Choose
Source Automatically / Set Source by Hand, Delete Repair; last, Delete Layer. The buttons are the card's (28, capsule,
12.5). Picking a repair on the picture lights its kind's tool, so the row and the page never disagree.

The 胶片与相纸 | 格式 band is not drawn over a repair layer's or a watermark's page (it was; it is the film's).

**Pairs and double exposures**: no makers, no tools, no + −: the rows, their ⋯, Balance, and the foot's line.

**What stays**: every document (nothing written changes: a layer's kind is where it is kept), the rows' order, each
act's one step of Undo and its words, `B` `E` `[` `]` `M` `⌥M` Esc ⌫ ↑ ↓, the secondary-click menus, VoiceOver's actions.

---

## 16. Light Leak is a section of its own (2026-12-23)

The owner: "漏光控制要从效果里单独拉出来，变成和日期后背/效果/漏光等同的位置". Light Leak was the last part of Effects, under a
small heading of its own inside that section.

**Format's column**, a single frame's or a double exposure's, top to bottom:

```
  the film's size
▾ 片边 Film Edge                                   (switch)
▾ 日期后背 Date Back                               (switch)
▾ 漏光 Light Leak                                   光带 · 边缘漏光     ← new header; its own fold
    关  自动  光带  漫光  光斑
    ⚄ 随机
    强度      ──────●────────  1.00
    边缘漏光                                  (switch)
    强度      ──────●────────  1.00
  移除防光晕层                                  (switch)
▾ 效果 Effects
    颗粒 · 光晕 · 散射 · 眩光 · 成色剂
```

- **The header** is the column's (`ColumnSectionHeader`): **Light Leak / 漏光 / 光漏れ**, fold id
  `v5.develop.fold.leak`, its fold kept on its own (`develop.wide.leak.collapsed`, open until folded) and apart from
  Effects'. It has no switch: Off is one of the leak's kinds, and a switch beside the chips would say it twice. At its
  trailing edge, in `Theme.secondaryText`: folded, what is set (the kind's word, and Edge Burn where it is on: "Band ·
  Edge Burn", "Off"); open, only the reason a chosen kind is not drawn (the line the part's heading carried).
- **Its place is after Date Back and before Effects.** The leak is light that reached the film in the camera, as the
  back's stamp is, and which kinds a camera makes follows the format the film edge is cut for; Effects is the
  emulsion's and the paper's. Remove anti-halation layer stays directly over Effects, whose Halation it belongs to. And
  with film simulation off the sections that still answer (Film Edge, Date Back) stand together above the ones that do
  not.
- **Its content is as it was**: the kinds, Shuffle, Strength, Edge Burn and its Strength, less the inner hairline and
  heading the header replaces. It greys with the film off by its own line, unchanged.
- **Format's ↺ still covers it.** Film Edge and Date Back are left alone by ↺ because each is behind a switch of its
  own; the leak has none, and a reset that left a leak on the picture would not be one.
- A half-frame pair has no Light Leak, so no header. Nothing else moves: Copy Settings' Format line still ends with the
  leak, its steps in the history still read Light Leak, and no document changes.
- Drive: `fold.leak`; `fold.open` opens it with the others.

---

## 17. The film grid: each maker's All | Edge Print (2026-12-23)

The owner: "given how many new profile we have and we have the difference between those with reliable edge text
print / no text print, for each film brand we have the individual toggle that shows 'all film / with edge text
(印字)'". 121 films, and only some carry a maker's edge print the app can draw (`EdgeLook.of(stock).print`,
`FilmEdge/FilmEdgeStock.swift`: the one source; the grid keeps no list of its own). Someone who works with the film
edge wants to see only those; someone who does not wants every film.

```
KODAK ───────────────────────────────────────────  ( 全部 | 印字 )
[card] [card] [card] [card] [card]
FUJIFILM ────────────────────────────────────────  ( 全部 | 印字 )
[card] [card] …
CINESTILL ─────────────────────────────────────────────────────────      ← all of its films alike: no control
```

- **The control** stands at the trailing end of a maker's header in the **film** grid, after the hairline: a two-way,
  18 high in the header's 22, a `Theme.card` capsule with the white capsule on the side in force, 11.5 medium /
  semibold. Words: **All | Edge Print** / **全部 | 印字** / **すべて | 印字**; each side's help and VoiceOver name is
  **All films / 全部胶片 / すべてのフィルム** and **Films with an edge print / 有边缘印字的胶片 / 縁に印字のあるフィルム**. Ids
  `v5.develop.grid.film.edge.<maker>.all|print`. The papers' grid has none.
- **Each maker on its own**, kept across launches (`DevelopPanelPrefs.edgePrintBrands`, the makers set to Edge Print;
  nothing is written for All, the default), and one choice for the maker on every shelf.
- **A control that would do nothing is not drawn.** A maker carries it only where, among the cards the shelf shows,
  it has a film with an edge print and a film without. Where all of its films have one, or none has (on the whole
  grid, or on the shelf in front: Favourites with two Kodak films that both print), there is no control and **its
  choice is not applied there**: every card the shelf holds is shown. So a maker never vanishes, and never stands
  empty: Edge Print always leaves at least one card, and the way back is in the same header.
- **The chosen film stays.** With its maker on Edge Print, the frame's own film is shown in its place in the order
  even if it has no edge print, with its ring: the strip never hides what the picture is developed on. Choosing
  another film lets it go with the rest.
- **A push card follows its film** (Portra 800 +1 has an edge print because Portra 800 has).
- **The header held at the strip's top is the same header**, control and all, and takes the click.
- **Pressing it never loses the maker.** The makers above keep their rows, so the header does not move. If the strip
  was scrolled into that maker's cards (its header held at the top), it goes to that maker's rest: the header at the
  top, its first row under it.
- **The layout is the rule's, on the cards that are shown**: the rows, their rests, the strip's foot, the least and
  most a strip can be dragged to and the rows laid ahead of the window (`StockGridLayout`, `StripSplit`) are all
  computed from the filtered cards, so a strip narrowed to a few films is no taller than those films, and only cards
  on screen are asked for, as before.
- The rows that scroll sideways (the iPad's page, a narrow window) have no makers' headers, so no control, and are
  not filtered.
- `stock_previews_selftest` holds the rule: which makers carry the control, what Edge Print leaves, the chosen film
  kept, a push card with its film, a maker of one kind never narrowed.

---

## 18. No LUT interface in 2.5.0 (2026-12-23)

The owner: "准备打包的 2.5.0 版本会包含 LUT 相关代码，但是界面上不暴露", and "记得所有关于 LUT 的界面都要拿掉". A LUT manager in
Settings › Develop and compatibility with Adobe's profiles are planned for a later version; until then §7 (and §6's
fourth group and mark, and §11's notes on them) describe code that is built, compiled and tested, and that nobody can
reach. **One flag, `FeatureFlags.luts`, off**, hides every part of it, as `FeatureFlags.swift`'s rule says a feature is
held back: whole, its pages, its rows and every line that advertises it, while its settings stay in the model.

**Hidden while the flag is off**

| where | what |
|---|---|
| Edit's column | the LUT tool's section (`AdjustTool.lut`: not listed, not opened by anything, and Move Up / Move Down and a drag step over its kept place) |
| Edit Combinations | the Combinations \| LUTs switch and the LUTs side (the manager, Import LUT…, the encoding question, Remove) |
| Edit's Presets | the fourth mark and the fourth tick box of Save Preset; "Missing: name" on a row; the LUT's word in "Replaces …" |
| Copy Settings, Paste | the LUT group |
| Export | the line that says a picture was written without its missing LUT |
| Settings › Storage | the LUTs row, and its bytes in the total |
| a drop of a `.cube` file | nothing is offered, as before: it is no picture, and the drop says so in the words any such file gets |

Nowhere else names a LUT: no menu, no badge, no Settings entry. The user guides say one line where the tool and the
manager were described: **LUT will be released in future versions. / LUT 功能将在未来版本中推出。**

**What does not change**

- **A frame that already holds a LUT keeps its picture**, on the canvas, in its copies and in an export: the pass, the
  registry and the launch's read of the managed tables are untouched. Its history still names the steps that set it.
- **Nothing kept is rewritten**: a preset that holds the LUT group keeps it on disk, an edit keeps its reference, the
  managed tables stay in their folder.
- **Nothing new puts a LUT on a picture**: applying a preset that holds the LUT group applies its other groups and
  leaves the picture's LUT as it is. (A control that cannot be seen must not act.) Edit's Reset of everything still
  clears a LUT with the rest, as it clears every part of Layer 2.
- The agents' and MCP tools' LUT parts are left as they are.

**Turning it on, for the checks that hold the hidden code**: the flag is a `var` the app never sets. A Debug build's
launch with `--lut-interface` sets it, and `--lut-check` implies it (`tools/lut_check.sh`); `lut_selftest`,
`layer2_lut_selftest` and the presets' self-tests set it where they hold the LUT's group. A release build has no way
to turn it on.
