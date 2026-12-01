# SpektraLab 2.5.0 — the new pages and controls (2026-11-24)

The drawings for what `docs/prd/2026-11-23-2.5.0-bedrock.md` §5 puts in 2.5.0. Each section is one surface: where
it stands, what it holds, its words in both languages, its states, and what it must refuse. `PAGES.md` holds for
all of them (the shared parts, Mac points against scene points, no "…" and no text outside its frame, accent only
for actions and state, selection is the white capsule or the white frame, type never below 11 Mac points), and so
does `design/MAC-LIBRARY-UI.md` for anything in the library or Settings.

**The owner's open decisions, as taken here** (bedrock §4; each is the conservative reading and is cheap to turn):

| | taken as |
|---|---|
| D1 | The Layers "+" stays a plain New Layer button; Repair has its own button beside it (§1). |
| D2 | Grain Softness ships as the control the carry tree has. |
| D4 | A stock card's key carries no repairs, masks or Layer 2. |
| D5 | No digital grain and no new effect. Film simulation off is named and the effects say why they are unavailable (§9). |
| D6 | A LUT declares its encoding when imported (sRGB preselected). It is part of the SDR look: the HDR ratio is taken before it (§7). |
| D7 | No automatic develop of new photos. Develop with Defaults is always asked for (§5). |
| D8 | No Repair source preview; Repair defers the film render and offers Develop Now (§1). |
| D9 | Scope is bedrock §5: M1, M2 and M3 without digital grain. The spikes are not built. |

Words are given as English / 中文. A sentence that carries a number is written so the number can be any size.

---

## 1. Repair: its own entry, and the canvas while it is open

**Entry.** In the 图层 panel's tool row, immediately after the "+" disc (`layers.add`), a second disc of the same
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

A sheet, in Mac points, 560 wide, as tall as its rows up to the window:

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
- Escape and Cancel close it and change nothing that was not already relinked. Focus returns to the grid.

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
- **Save Preset** is a popover from the +: a name field, then one tick box per group with what the group holds
  now on a second line in `Theme.dim` (the words Copy Settings uses). A group at rest is unticked to begin with.
  Under them, in `Theme.secondaryText`: **Masks, repairs and crop are not saved. / 蒙版、修复与裁剪不会保存。**
  Save is disabled with no name or no group; a name already used asks **Replace / 替换**.
- A preset made by a newer SpektraLab that this build cannot read is listed, dimmed, with **Made by a newer
  SpektraLab / 由更新版本的 SpektraLab 创建**, cannot be applied, and is never rewritten or dropped.
- A preset that names a LUT the app no longer has shows `exclamationmark.triangle` in `Theme.danger` on its LUT
  mark; applying it applies the other groups and leaves §7's missing state on the LUT.

The LUT group and mark arrive with §7; until then the row has three marks.

---

## 7. LUTs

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

With it off, 胶片与相纸 and 格式 keep every control where it is, dimmed and not answering, their values kept:
the film and paper strips, 片边, 日期后背, 移除防光晕 and the effects (颗粒 光晕 散射 眩光 成色剂). One line stands at the
top of each of the two tabs, in `Theme.secondaryText`, with the way back beside it:

**Film simulation is off. These need a film: they come back as you left them. / 胶片模拟已关闭。这些需要胶片，重新开启后
会恢复原样。**  `TextButton` **Turn On / 开启**

Decode's exposure, white balance and curve, the crop, Repair and everything in 编辑 stay live. Nothing new is
rendered: no effect is added to a picture with no film in 2.5.0.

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
every folder beside the chosen one. Cancel is still offered beside Done once every row is relinked.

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
and keeps "No Film Simulation" where the whole line does not fit.

**Not built, as planned:** Move to Trash, single-file relink, automatic develop of new photos, a view of the healed
source before the film, digital grain, layered PSD, native printing and PDF.
