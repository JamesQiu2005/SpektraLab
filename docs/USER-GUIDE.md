# SpektraLab for Mac user guide

**English** · [简体中文](USER-GUIDE.zh-CN.md)

![SpektraLab 2's Develop page: an elk on Kodak Portra 400, printed on Kodak Portra Endura](../screenshots/Screenshot_v2.png)

This guide began with version 2.4.0. Sections 4 and 13 include the 2.5.2 changes to Trash, Capture One copies, client proofs and export. Names in **bold** are the app’s labels.

## Contents

1. [What SpektraLab is](#1-what-spektralab-is)
2. [Install and requirements](#2-install-and-requirements)
3. [The window](#3-the-window)
4. [Library](#4-library)
5. [Import](#5-import)
6. [Develop](#6-develop)
7. [Crop, straighten, perspective](#7-crop-straighten-perspective)
8. [Edit](#8-edit)
9. [Mask layers](#9-mask-layers)
10. [Half-frame pairs](#10-half-frame-pairs)
11. [Double exposures](#11-double-exposures)
12. [Edit history](#12-edit-history)
13. [Export](#13-export)
14. [Light Table](#14-light-table)
15. [Settings](#15-settings)
16. [Agents: the command line and MCP](#16-agents-the-command-line-and-mcp)
17. [Keyboard shortcuts](#17-keyboard-shortcuts)
18. [Updates, versions and where your data lives](#18-updates-versions-and-where-your-data-lives)
19. [Troubleshooting and FAQ](#19-troubleshooting-and-faq)

---

## 1. What SpektraLab is

SpektraLab is a film darkroom for the Mac. You open a photograph, choose a film and a paper, and SpektraLab works out the print the way a darkroom would: light goes through the film's dye layers, the film is developed, and light goes through the film onto the paper. Grain, halation (the glow around bright points) and the other effects are part of that process, and they scale with the size of the film frame. The result is made at full resolution.

It is a simulation of a physical process, not a set of filters. The engine behind it is a C++/Metal implementation derived from [spektrafilm](https://github.com/andreavolpato/spektrafilm) by Andrea Volpato (GPL-3.0-or-later).

**What it is not.** SpektraLab is not a retoucher: there is no face retouching. The repairs it makes are of the capture itself: **Repair** layers (9.5) heal dust spots and scratches, or clone one place over another, before the film. After the print, **Edit** gives you Light, Curve and Colour adjustments on the finished picture. **Mask layers** (section 9) let you change the light and colour of one part of a picture, before the film or after the print, the way a darkroom dodges and burns. If you want to retouch a face, do it in other software.

**What it does:**

- Colour negative, slide, cine negative and print film, and colour and black-and-white papers.
- A library of SpektraLab catalogs and sessions, with ratings, colour labels and variants.
- Capture One catalogs and sessions, read-only. SpektraLab never writes to them.
- Film Edge (the rebate, perforations, edge print and frame numbers), Date Back, Light Leak, half-frame pairs and double exposures.
- Mask layers, lens correction, and an edit history that is kept after the app quits.
- A Light Table where developed frames lie at their true size.
- Export to JPEG, HEIF, PNG and TIFF.
- A command line and an MCP server, so other programs can drive it.
- English, 简体中文, 繁體中文 and 日本語.

**Licence.** The app and the engine are GPL-3.0-or-later. The colour film and paper profiles are spektrafilm's (CC BY-SA 4.0). The black-and-white films and their paper are SpektraLab's own profiles, built from the makers' published data sheets, also CC BY-SA 4.0. **Settings › General › Licences and credits** has the full notices.

---

## 2. Install and requirements

- **macOS 14 or later** (from 2.4.2; macOS 15 before), on **Apple silicon** or an **Intel Mac** (from 2.3.2). On macOS 14 a few things are not there: dragging a selection rectangle (a marquee) works, but a chosen film or paper's card is not scrolled into view in the stock strip, and clicking away from a text field does not end its editing (Return, Esc or Tab does).
- The download is a single disk image (DMG), signed and notarised. Open it and drag SpektraLab into your Applications folder.
- The DMG is universal: one download for Apple silicon and Intel Macs. Before 2.3.2 the engine refused to start on Intel Macs. 2.3.2 fixes that, and has been tested on one Intel Mac: a Mac mini 2018 with an AMD Radeon RX 590 eGPU. Other Intel Macs, and Intel integrated graphics in particular, have not been tried yet.
- Xcode 27 only matters if you build SpektraLab from source. Using the app does not need it.
- Nothing needs Python, at install time or at run time.

SpektraLab is free and open source.

---

## 3. The window

SpektraLab has one main window. It is laid out like this:

- **A left column.** At its top is a row of three modes: **Library**, **Develop** and **Edit**. Under the row is what belongs to the mode: in Library, the sidebar; in Develop and Edit, the histogram, the **Layers** card and the controls.
- **The picture** in the middle.
- **A browser** at the right: a grid of the pictures in the current collection. It is shared by all three modes, so you can click another picture while you are developing.
- **An info strip** under the picture, in every mode. It shows the exposure, the file name, the rating and colour label, and (in Develop and Edit) what the develop is doing: for example "Developed", then the film and paper. When you choose several pictures it says how many.
- **A bar** along the top. At its left are the controls that all modes share: **Sidebar** (hide or show the left column), **Viewer** (the picture beside the grid, on or off), **Grid** (the grid takes the whole window), **Light Table**, **Crop** and **Sort**. In the middle is the mode row, once the window is wide enough. At the right, in Develop and Edit, are Undo, Redo, the "···" menu, Paste Settings, Compare and Export; in the Library, **Combine** (section 11).

Four things are full-window pages, not modes: the **Light Table**, **Import**, **Export** and **Settings**. Each has its own way back.

Some useful habits:

- Click a picture in the browser to choose it. In Develop or Edit, that opens it on the canvas.
- Drag the line between the left column and the picture to change the column's width. The width is kept.
- **Settings › Appearance** sets Light, Dark or System mode, the background colour and the interface scale (80, 100, 120 or 150 %).

---

## 4. Library

The Library is where your pictures are listed. It is modelled on Capture One's Library tool, so if you know that, most of it will be familiar.

### 4.1 Sources

A **source** is somewhere pictures live. The source picker at the top of the Library sidebar lists them:

| Source | What it is |
|---|---|
| **SpektraLab catalog** (`.spkcatalog`) | A catalog SpektraLab keeps for you. You choose where the file lives, and you can have several. By default, importing into a catalog leaves your files where they are (it references them). |
| **SpektraLab session** (a folder with `Capture`, `Selects`, `Output` and `Trash` folders, plus a `.spksession` file) | A working folder for one shoot. By default, importing into a session copies the files into its `Capture` folder. |
| **Capture One catalog** (`.cocatalog`) | Read one way. See 4.3. |
| **Capture One session** (a folder with a `.cosessiondb`) | Its picture files are listed as a folder. SpektraLab does not read the session's database. |
| **A linked folder** | Any Finder folder. SpektraLab lists the pictures in it and keeps the list in step with the folder. |

**To make a catalog:** use the **+** menu below the sidebar, or the source picker, and choose **New Catalog…**. Give it a name and a place. If the name is taken at that place, SpektraLab asks you to pick another. **To open one:** choose **Open Catalog or Folder…** in the same menu. It accepts a `.spkcatalog`, a SpektraLab session folder, a `.cocatalog`, a Capture One session folder, or any other folder (which becomes a linked folder).

The first time you start with no catalog, the Library says **No catalog yet** and offers **New Catalog…**.

**Linked folders and kept folders are kept in step.** When you select such a source, and when you come back to the app (at most once a minute), SpektraLab looks at the folder:

- A new file is added.
- A file that moved keeps its row, so it keeps its rating, label and edit.
- A file that went missing is hidden, and comes back if the file does.
- A folder on a disk that is not connected is marked as not connected, and nothing in it changes.

Choose **Read Again** in the **+** menu to refresh a source. **Remove from List** takes the source off the list and leaves files on disk. Confirming deletion from SpektraLab Trash can move original files from a linked folder to macOS Trash (section 4.6).

**When a folder of originals has moved** (2.5.0), or a disk comes back under another name, its pictures read **Not connected**. Choose them in the grid or the Develop browser and choose **Locate Missing Originals…** from a picture's menu (it is there only when a chosen picture is missing), or choose **Locate…** beside the folder in **Settings › Library**. The sheet lists each missing folder once (a folder inside it goes with it). Choose **Choose Folder…** and pick where the folder is now: before anything is changed, SpektraLab looks there for each of the folder's pictures under its own name and says what it found, **18 of 18 found** or **16 of 18 found. 2 will stay missing.** A folder holding none of them, the folder's old place, a folder inside it, or a folder the catalog already has are refused with the reason. **Relink N Folders** relinks each folder on its own: every picture in it, not only the chosen ones, keeps its edits, history, rating, label, albums, variants and place in a pair or double exposure, and is read from the new place from then on. A folder that cannot be relinked stays exactly where it was and says why. Relinking is by whole folder; a single picture moved out of a connected folder on its own is not relinked this way (put it back, or import it from where it is). Pictures of a Capture One catalog or session are located in Capture One (then choose **Read Again**); it is not offered while an export, an import or Develop with Defaults is running.

### 4.2 The sidebar

The sidebar has three tabs: **Library**, **Filters** and **Info**.

**Library tab.** An outline of the source's collections, each with a count:

- **Catalog Collections**: **All Images**, **Recent Imports** (each import under its own time), **Recent Captures**, **In Catalog** and **Trash**.
- **User Collections**: projects, groups and albums. SpektraLab's own sources have **Favourites** here.
- **Folders**: the folder tree, each folder under its disk.

A collection's menu has **Open in Develop**. Capture One's own collection names are shown as Capture One names them.

**Filters tab.** Tick values to narrow the grid. The facets are **Rating**, **Colour Label**, **Date** (year, then month), **Camera**, **Lens**, **File Type** and **Keywords** (when there are any). SpektraLab adds one of its own: **Opened in Develop**. Each value shows a count, worked out with your other ticks applied. **Clear Filters** removes them all. The **Filter** field at the bottom of the sidebar narrows the rows of the tab you are looking at.

**Info tab.** The chosen picture's details: when it was taken, camera and lens, exposure, size, film, whether it is developed, and where the original is. A picture with several variants has a **Variant** row, for example "2 of 3".

At the top of the sidebar are **Import** and **Export** buttons.

### 4.3 Capture One catalogs and sessions

SpektraLab can show a Capture One catalog or session in the Library. This is strictly one way.

- **A catalog** is read through a snapshot. SpektraLab copies the catalog's database file to a temporary place, checks the copy, and reads only the copy. Your `.cocatalog` is never opened for writing.
- **Nothing goes back to Capture One.** No rating, label, album, Trash flag or file is ever written to Capture One's files.
- **Ratings and colour labels** you set in SpektraLab are SpektraLab's own. They are kept in a mirror that SpektraLab holds for the catalog, and Capture One's original rating stays beside them. Edits you make in Develop and Edit stay in SpektraLab too.
- **While Capture One is writing** to its catalog, SpektraLab cannot read it. The source then shows **Capture One is writing to it: read again in a moment**. Wait, then use **Read Again**.
- **A smart album** is listed but greyed: SpektraLab does not evaluate Capture One's smart albums. Capture One's own albums cannot be renamed or added to from SpektraLab.
- For new imports, use a SpektraLab catalog or session. A linked Capture One source is read-only.
- **Copy to SpektraLab Catalog…** creates an updatable catalog that references the original photographs. **Update from Capture One** brings in later changes. Those originals stay protected.
- To cull an independent set of files, choose **Delete…** or **Empty Trash…** in a linked source’s Trash. In the protection alert, choose **Copy as Independent Catalog…** or **Copy as Independent Session…** and select a new location. Connect the disks with your originals and allow space for the entire shoot. The new library contains its own copies of the photographs and has no Capture One update link. Check the source name before continuing.
- A Capture One picture becomes a SpektraLab frame the first time you open it in Develop. Browsing a catalog of ten thousand pictures develops nothing.

There is no Lightroom support.

### 4.4 The grid

The grid shows the pictures of the current collection. Its header has a **Sort** menu (**Date Taken**, **Name**, **Rating**, **Date Imported**, **Date Added**), an ascending/descending button, the count, a thumbnail size slider and a **Search** field (file names).

Each cell can show badges under the picture: the rating, the colour label and the film. A picture with more than one variant also says which it is, for example "2 / 3" (see 4.7).

| Do this | To get this |
|---|---|
| Click | Choose one picture |
| ⌘-click / ⇧-click | Add or remove one / choose a run |
| Double-click, or Return | Open in Develop |
| Arrow keys | Move the choice (with ⇧, extend it) |
| ⌘A, ⇧⌘A, ⌘I | Select all, select none, invert |
| ⌘+ / ⌘− | Larger / smaller thumbnails |
| Delete | Remove SpektraLab's edit and preview of the chosen pictures it has opened (it asks first, and says what goes with them) |

**The cell's menu** (secondary click) has: **Open in Develop**, **Put on Light Table**, **Combine** (**Double Exposure** and **Half-Frame Pair**), **Info**, **Export**, **Copy Settings**, **Edit History…** (with one picture chosen), **Paste Settings**, **Develop Preview** (or **Develop Previews**), **Favourite** or **Unfavourite**, **New Variant**, **Clone Variant**, **Delete Variant** (where the picture has more than one), and **Move to SpektraLab Trash**. On several chosen pictures, Export, Paste, Favourite, the variant items and Move to SpektraLab Trash apply to all of them.

A picture that has never been developed shows the preview inside the file until you open it in Develop or export it. A picture whose edit has changed since its preview was made is marked **Preview out of date**. Use **Develop Preview** to make it again.

**Develop with Defaults…** (2.5.0; in a picture's menu, and in the sidebar's **+** menu for the folder or the catalog) develops many pictures at once with the film and paper **Settings › Develop** gives a new frame. Choose the scope (**Chosen pictures**, **This folder** or **This collection**, **Entire catalog** or session); the sheet counts it first and says how many will be developed. A picture you have edited in any way (a step in its history, a crop or turn, a mask, a layer, a repair, another film or paper) is left exactly as it is, and so is one you edit while it waits its turn. Pictures that are not connected, cannot be read, or are a pair or a double exposure are counted and skipped. The window stays yours while it runs: the info strip under the picture says **Developing 37 of 212** with **Stop**, which keeps what is done. At the end it says how many were developed, and how many were skipped (edited while they waited, or open in Develop, whose page develops them), failed or stopped, so the parts add up to the number the button said; if some failed, **Review** lists them with **Try Again**. **Stop** takes off only the develops the batch itself asked for: a develop you asked yourself meanwhile (Develop Preview, a preset applied from the grid) goes on. The film and paper are the ones the sheet showed, even if you choose another film elsewhere while it runs. Running it again on the same scope develops nothing it already developed. It does not start during an export, and an export waits for it. SpektraLab still never develops new photos by itself.

### 4.5 Ratings and colour labels

- **Rating:** press **0** to **5** with pictures chosen. This works in every mode. You can also click the stars in the info strip.
- **Colour label:** **Red**, **Orange**, **Yellow**, **Green**, **Blue**, **Pink** or **Purple**, or none. The keys **−**, **\*** and **+** set red, yellow and green. The info strip also has a label picker.

Ratings and labels work on SpektraLab catalogs and sessions, linked folders, and Capture One sources (where they are SpektraLab's own, see 4.3).

Use **X** to flag the selected variants as **Rejected**. Press it again on an entirely rejected selection to clear the flags. Filtering for rejects leaves files in place.

For client review, select pictures and choose **Client Proofs** in the Library sidebar. Save the numbered PDF, with up to twelve pictures per A4 page. Back on the same Mac and source, paste the client’s codes and review the matches before applying the selection. A code identifies a particular variant in that batch. Duplicate codes count once. The local mapping does not save a snapshot of past edits.

### 4.6 Trash

**Move to SpektraLab Trash** puts a photograph and all its variants in that source’s **Trash** collection. The original stays where it is. **Put Back** returns the photograph with its edits. To remove just one of several edits, use **Delete Variant** instead.

Inside **Trash**, choose **Delete…** for the selected photographs. To include everything, even pictures hidden by a filter, open the sidebar **Trash** row’s menu and choose **Empty Trash…**. Check the source and count in the confirmation. **Cancel** leaves the files and records alone.

After confirmation SpektraLab moves each eligible original to **macOS Trash** before removing its record, variants and edits. This includes referenced files in Finder folders. Finder can recover a file while it remains in macOS Trash. **Restoring the file in Finder cannot recover deleted edits or variants.**

If a disk is offline, a file has been replaced or a move fails, the affected record stays in SpektraLab Trash. Check the reported results before retrying. Reconnect missing disks first. If the app asks to upgrade an older library, make a backup before approving the upgrade.

Linked Capture One sources are protected. Use the protection alert to make a separate copy of the shoot (section 4.3).

### 4.7 Variants

A **variant** is another edit of the same photograph, as in Capture One. Each variant is a cell of its own in the grid, beside the picture's other variants, with its own film and paper, settings, rating, colour label and edit history. The file on disk is the same one.

- **New Variant** (**F2**) makes a variant that starts as a picture newly opened does.
- **Clone Variant** (**F3**) makes a variant with a copy of the whole edit of the one it was made from.
- **Delete Variant** deletes a variant's edit, previews and edit history, after asking. The file stays. It is offered only where the picture has more than one variant, and a picture's last variant cannot be deleted (to take the picture away, see 4.6).

The three are in the cell's menu, and in the **Image** menu in the menu bar. In Develop and Edit they act on the open picture, and the new variant opens on the page; in the Library they act on the chosen pictures, one new variant for each. Variants are kept in SpektraLab catalogs and sessions and in linked folders. A half-frame pair or a double exposure has no variants: the items are greyed and say why.

- **The badge.** A cell of a picture with several variants says which it is, "2 / 3", and the Info tab has a **Variant** row.
- **Exporting.** The second and later variants of a picture are exported with `-2`, `-3` at the end of the file name, so two variants never take each other's name.
- **Capture One's own variants** are shown as cells too, each with its own SpektraLab edit. SpektraLab never deletes them: delete a Capture One variant in Capture One.

---

## 5. Import

Open the Import page with the **Import** button in the sidebar, **+ › Import…**, **File › Import** or **⇧⌘I**. You can also drag pictures, folders or catalogs onto the window; the page says **Drop to Import** while you hold them over it. SpektraLab then opens the page with what you dropped.

The page is modelled on Capture One's Import Images window. On the left are the settings; on the right is a grid of what was found.

- **Import From.** Choose a folder or pictures (**Choose…**). **Include Subfolders** is on by default.
- **What is imported.** RAW, JPEG, HEIF, TIFF, PNG and DNG files. Sidecars and movies are left out.
- **Import To.** A SpektraLab catalog or session. The default is the one selected in the Library, else the last one you opened, else **New Catalog…**, which makes a "SpektraLab Catalog" in your Pictures folder when the import starts.
- **Placement.** For a catalog: **Add to Catalog** (your files stay where they are), **Copy to Folder…** (SpektraLab copies the files to a folder you choose and adds the copies; the originals are only read, and nothing is overwritten), or **Copy into the Catalog** (into the catalog's own `Originals` folder, sorted by date). For a session: **Add to Session**, **Copy into the Session's Capture Folder** (the default), or **Copy to Folder…**. Pictures dropped from another app must be copied.
- **Exclude Duplicates.** A file that the destination already holds (same path, or same name and size) is greyed and not imported.
- **Collection.** Each import becomes one entry under **Recent Imports**.
- **Filters.** Narrow what is shown by **Format** and **Date Taken**.
- **Choosing.** The grid works like the Library's: click, ⌘-click, ⇧-click, drag a box. The button reads **Import All (n)** with nothing chosen, and **Import n Selected** when you have chosen some. Esc cancels.

Importing does not develop anything. A picture is developed when you open it in Develop, paste settings onto it, or export it.

---

## 6. Develop

Choose **Develop** in the mode row. The column has two tabs, **Film & Paper** and **Format**, under the histogram and the **Layers** card (6.9). A few controls (the "···" menu, Undo, Compare, Export) are in the top bar. Each section of the column folds away with a click on its title, and the fold is remembered.

The picture follows a slider as you drag it. Settings that only affect the print are re-printed quickly from the same negative. Settings that affect the film develop it again, so the picture can come a moment behind the pointer. The number always follows the pointer, and when you let go the picture is made for where you stopped. The info strip says what it is doing.

**Sliders.** A slider's knob stays under the pointer while you drag it. The number box beside it works too: drag sideways across it to change the value (with ⇧ in larger steps, with ⌥ in finer ones), or click it to type, then **↑** and **↓** step the number (⇧ ten steps, ⌥ a tenth), Return or Tab takes what you typed, and **Esc** puts the number back.

### 6.1 Film & Paper

Two strips of cards, with **Decode** under them.

**The Film strip and the Paper strip.** Each card shows your picture through that film, or on that paper. Click a card to choose it. Each strip has a pill with a menu, **Film · All** and **Paper · All**, that narrows the strip to a shelf. The film shelves are **All**, **Negative**, **Positive**, **Cine** and **B&W**. The paper shelves are **All**, **Standard** and **B&W**. In the column the films stand under their makers' names. Where a maker has films with a known edge print and films without, the line with its name carries **All | Edge Print**: **Edge Print** narrows that maker's films to those whose name and numbers Film Edge can print on the rebate. Each maker keeps its own choice, and the film your picture is on always stays in the strip. A chevron at the right of each strip folds it away, and the fold is remembered. A wheel or trackpad scrolls a strip sideways.

The rules for pairing are physical, and the cards show them:

- **A negative film is printed on a paper.** When you choose a film, it brings its own paper. On the Paper strip, that paper wears a small dot in the film's colour. The dot means "the film's own paper". You can choose another.
- **A slide (Positive) film is scanned, never printed.** There is no paper for it, and every paper card is greyed. The page says "A slide is the picture itself: it is scanned, not printed."
- **Silver on silver, colour on colour.** A black-and-white film prints only on the black-and-white paper, and a colour film only on a colour paper. A paper that cannot print the chosen film is greyed, and cannot be chosen.

While a develop is running the card shows a spinner. If a card could not be made, it shows a retry mark; use **Retry** from its menu.

A card compares films and papers, so it shows your picture developed through them and nothing added after: not your dust and scratch repairs, mask layers, Edit's adjustments or watermarks. Changing any of those leaves every card as it was, with nothing to make again (from 2.5.0).

**Apply Film Emulation.** A switch under Decode. It decides whether the picture gets the film's colour, blur and grain. Turned off, the picture is Apple's own decode of the file, with Edit still on top; the paper, Film Exposure, the Decode curve and the effects stand down. **Film Edge**, **Date Back** and **Light Leak** are not affected: they stay as you set them, so you can have a plain digital picture inside a full film edge. While one of them is on you can still choose the film, because the film decides what is printed. White balance still works. A half-frame pair and a double exposure have no such switch: they are always developed through the film. Where the pair's name would stand (the line under the picture, Copy Settings' **Film & Paper**) it reads **No Film Simulation**, and Film & Paper and Format each have a line at the top saying what is off, with **Turn On** beside it: everything comes back exactly as you left it. A photo you switched off in an earlier version opens as it looked, without its film edge or date; turn the film on, or Film Edge itself, to have them.

**The Digital Intermediate card.** The last card of the Paper strip, under a colour negative, is **Digital Intermediate**. It is not a paper. Choosing it scans the negative in place of printing it: you get a flat, neutral scan of the negative, with no paper's contrast, the kind of file a lab sends before grading. The paper you had chosen is kept underneath. To go back, choose any paper card, and that paper prints again. The card is not offered under a slide or under a black-and-white film.

**Decode.** What is done to the scene before it reaches the film, and below that the print's enlarger and the picture's HDR. Its title line folds it. It has three parts, each with its own reset (↺), and then two groups that fold on their own:

- **Exposure**: **Film Exposure**, from −8 to +8 EV. It changes how much light the negative gets. It is not a brightness control: the enlarger re-times the print, so the print's mid-grey does not simply follow it. If you want the picture brighter or darker, use Edit's **Brightness**.
- **White Balance**: **Temperature** (2000–10000 K) and **Tint**. These work on RAW files only. A JPEG or TIFF already had its white balance set by the camera. The camera's own balance is **As Shot**. The eyedropper beside the reset (**Neutral grey**) sets the balance from a click on something grey in the picture; it is greyed on a half-frame pair and while Film Edge is on.
- **Curve**: a curve on the scene before the film, in stops around the metered mid-grey (±8). Behind it, the plot shows the scene **after** the curve, light inside what the film and paper hold and dim beyond, so you see what a drag does while you drag. RGB and Luma draw it in grey; Red, Green and Blue draw their own channel. It replaces the old Scene Placement. A picture that had a Scene Placement before keeps it, so it does not change, and Develop's reset removes it.
- **Enlarger**: the print's four controls, with a reset (↺) for all four. **Brightness** (−3 to +3 stops) is the enlarger's exposure. **Yellow** and **Magenta** (−1 to +1) are the filters in the enlarger head; a negative prints the other way round, so each says where it takes the picture (→ blue, → green; on the black-and-white paper → softer, → harder). **Pre-flash** (0 to 1) is a flash of plain light on the paper before the print, which softens the highlights. The group is greyed where nothing is printed: film emulation off, a slide, a scanned film or the Digital Intermediate.
- **High Dynamic Range**: **Extended Dynamic Range (EDR)**, which keeps the print's range past paper white; **Enable HDR**, which shows the picture's highlights past SDR white on an HDR screen and exports them with a gain map; and **HDR Peak Brightness** (0.5 to 4 stops above SDR white, 2 by default), how far those highlights may go. Enable HDR is greyed when no screen of this Mac can show HDR, and while EDR is on. See *HDR files* below.

The ↺ of Film & Paper puts back the whole of Decode.

**Metering.** SpektraLab meters each picture itself, and Film Exposure is added to that. This is why pasting settings does not paste a number that was solved for another picture: each picture meters its own exposure.

**Lens correction** is each RAW picture's own, under **Edit › Lens › Lens Correction** (section 8.2).

**Enable HDR is remembered.** Switching Enable HDR on a picture also sets **Settings › Develop › Enable HDR by Default**, so the pictures that were never switched follow what you chose last, after a relaunch too. A picture you switched keeps its own choice, and Undo takes back that picture's choice only.

**HDR files.** A picture with Enable HDR on is exported as an SDR picture with an **Apple gain map** (JPEG and HEIF). Apple Photos, Preview and Safari show it in HDR on an HDR screen. **Lightroom and Camera Raw cannot read SpektraLab's gain map yet**: they open the SDR picture only. Compatibility with them will come in a future version. The SDR picture is the same with Enable HDR on or off.

### 6.2 Format

The second tab, **Format**, is the film's frame and what is exposed onto it.

**The film's size** (**Size**). Cards for **110**, **APS**, **135** and **120**. The size tells SpektraLab how large your frame is on the film, in millimetres, and grain, halation and coupler diffusion scale with it. A large format makes finer grain. When Film Edge is on, the size is the Film Edge's format instead and the cards stand down.

**Film Edge.** A switch with a fold. Turned on, the frame is printed on its own film: the rebate, the perforations, the stock's edge print and frame numbers, as a scan of the strip would show them. Under it:

- **Adjust Framing** opens the crop page. With Film Edge on, the crop box is the film's gate, and you move and enlarge the picture under it.
- **Format**: 135, Half, 645, 6×6, 6×7, 6×8, 6×9, XPan, **135 Full Width**, 6×12 or 6×17. A filter over the cards, **All** · **135** · **120** · **Wide**, shows one family at a time (Wide is XPan, 135 Full Width, 6×12 and 6×17), and the filter is remembered. If it hides the format you chose, a line under it names that format. A format that the chosen film was never made in is shown but cannot be chosen, and the page says why.
- **135 Full Width** is a 72 × 36 mm frame across the whole width of 35 mm film, over the perforations. Its **View** is always **Strip**, so that row is greyed.
- **View**: **Strip** (the film's full width) or **Filed** (a sliver of film around the frame).
- The edge tools: **Gate** (the shape of the frame's corners, which a camera body decides), **Holes** (their colour, **White** or **Black**, on a perforated format), **Edge fog**, **Spool leaks**, and **Brightness** of the edge print. **Body** says which camera the film was shot through. **Another** gives it a different body. **Frame no.** and **Advance** set the frame number.
- **Perforations**, on a 120 format: a switch for keyholes, as on 120 cut from 65 mm motion-picture film. With it on, the holes bite into the picture's long edges, you choose their colour, and no edge print is drawn. A Vision3 film opens its 120 formats with it on.
- **Fujifilm's stripes.** A Fujifilm colour negative carries Fujifilm's red and green edge stripes on 135, Half, XPan and 135 Full Width. Fujifilm slides and 120 do not.
- **Turn the film a quarter** (↻) turns the film.

**Date Back.** A switch with a fold. It exposes a date onto the negative, the way a camera's date back does, and the digits glow as a date back's light does on film. You choose a face (**LCD**, **Dots**, **Data**, which prints the shutter and aperture between frames and needs Film Edge, or **Perforation Data**), the **Corner**, the **Size** and the **Brightness**. A face that the chosen format never printed cannot be chosen.

- **Perforation Data** prints the shooting data between the holes along the film's edge, one field between each pair of holes: the exposure mode, the metering, the shutter, the aperture and the exposure compensation, read from the photograph's own file. A field the file does not have is left out. It needs Film Edge on 135 or Half.

**Remove anti-halation layer.** A switch the page labels *Experimental simulation for all stocks*. It takes the film's anti-halation layer out of the simulation.

**Effects.** Six rulers, in this order:

| Effect | What it does |
|---|---|
| **Grain** | Strength of grain. 1.00× is the film's own: for a colour film, the granularity its maker publishes, or where no comparable figure is published, what a film of its speed has. |
| **Grain Softness** | Softens the grain without softening the picture, in micrometres on the film, from 0 to 16. 0 is the film's own grain. Greyed when Grain is at 0. |
| **Halation** | The glow around bright points, from light that passes through the film and comes back. 1.00× is the film's own. |
| **Scatter** | How far light spreads inside the emulsion. 0 is none. |
| **Glare** | The paper's veil: light spread across the print. Greyed when nothing is printed (a scan has none). |
| **Couplers** | How strongly the film's layers hold each other back (DIR couplers). 1.00× is the film's own. |

**Light Leak.** A section of its own in Format, between Date Back and the effects, folding as they do (folded, its header says what is set): light that reached the film without passing through the lens, with or without Film Edge. Choose a kind: **Off**, **Auto** (the camera body decides), **Band** (a band across the film from a worn seal), **Wash** (a glow along the film from one end) or **Spot** (a round leak from a 120 back's window; it needs a 120 film edge, and the page says so). **Strength** goes from 0 to 4 (1 by default). The leak's colour is the film's own response to the light. Changing it develops the picture again. A half-frame pair has no Light Leak.

The ↺ of Format puts back the format, the effects, the couplers and the light leak. It does not touch Film Edge or Date Back, which have their own switches.

**Remember:** a film or paper profile is a measurement. SpektraLab does not offer controls that bend the material. The sliders move what a darkroom can move.

### 6.3 Copy, paste and edit combinations

**Copy Settings** takes the settings of one picture so you can paste them onto others.

- **⌘C** copies the open picture's settings (in the Library, the chosen picture's) with the groups you last ticked. **⇧⌘C** opens the **Copy Settings** sheet first, so you can choose the groups.
- The groups are **Film & Paper**, **Film Exposure**, **Decode**, **Format**, **Film Edge & Date Back** and **High Dynamic Range** (these two not ticked at first), then under **Darkroom** **Enlarger**, **Couplers** and **Pre-flash**, then **Light**, **Curve**, **Colour**, **Lens** (Edit's soft filter) and **Lens Correction** (on or off, the profile and its amounts; not ticked at first, and never kept in an edit combination). Under each name the sheet shows what the group holds for this picture. Mask layers are not copied, and an edit combination does not keep them.
- **⌘V** (or the paste button, **Paste Settings**) pastes onto the open picture, or onto every chosen picture in the Library. Pasting writes settings, not solved numbers: each picture meters its own exposure and keeps its own white balance under As Shot. A crop, the framing and the picture's film-edge seed never travel. If a pasted film or paper does not exist in this build, SpektraLab says **Unavailable materials**.
- After a paste in the Library, the pictures' previews are developed again (the sidebar says "Developing N pictures", with a **Stop** button).
- The paste button is greyed with **Nothing is copied yet** until you copy.

**Edit Combinations** (in the "···" menu; called **Presets** before 2.5.0) keep a look across Develop and Edit under a name. **Save Combination** saves chosen groups of the open picture. Click a combination to apply it. Each has **Rename** and **Delete**, and **Undo Delete** brings back the last one deleted. A combination saved by a newer SpektraLab is listed, dimmed, as **Made by a newer SpektraLab**, and cannot be applied; one that cannot be read is listed as **This combination could not be read**. Both are kept in the file exactly as they are, whatever you save, rename or delete beside them. The combinations you saved before 2.5.0 are all there under the new name, and the steps they made in a picture's history read **Combination: name**. Edit's own **Presets**, which keep only Edit's adjustments, are in section 8.1.

### 6.4 Compare, the original, undo and redo

- **Compare** (the button in the top bar, or **Y**) splits the picture: the original as decoded on one side, the developed picture on the other. Drag the divider. Secondary-click the button to show **Original** or **Process** (the developed picture) on its own.
- Hold **Space** to see the original while the key is down. In **Settings › General › Keyboard › Space bar** you can choose **Press to switch** instead, so each press switches between the original and the develop.
- **Undo** and **Redo** (⌘Z, ⇧⌘Z) walk back through your edits. One slider drag is one step. The steps are kept after SpektraLab quits (section 12).
- **Reset** (⌘R, or in the "···" menu) puts back what the current tab holds. It asks first.

### 6.5 The "···" menu

The round "···" button in the top bar (labelled **Edit actions**) has: **Undo**, **Redo**, **Reset**, **Copy Settings**, **Edit Combinations** and **Settings** (which opens the Settings page).

### 6.6 Canvas Colour Space

The canvas shows the picture in Display P3, the widest space a Mac display shows. **Canvas Colour Space** lets you judge it as a file in another space would hold it. The choices are **ProPhoto RGB**, **Display P3**, **Adobe RGB** and **sRGB**.

- **ProPhoto RGB** and **Display P3** show the picture as made. On a Display P3 screen they look the same. The choice says which space you are judging for.
- **Adobe RGB** and **sRGB** *proof* the picture: they put it through SpektraLab's own gamut compression into that space and show what an exported file in that space holds. Strong colours may look less saturated. Nothing about the edit changes.

This is only the canvas. It never changes the edit or the export. The Export page has its own proof, which follows the recipe (section 13).

### 6.7 Zoom

On a trackpad, pinch to zoom and slide two fingers to move around the picture. With a mouse, turn the wheel to zoom and drag to move around. Hold **⌘** as you start to scroll and any scroll zooms about the pointer: use this if a mouse utility (Mac Mouse Fix, for one) makes your wheel scroll as a trackpad does. **,** fits the picture to the window, **.** shows it at actual size (1:1), and ⌘+ and ⌘− zoom in and out. The largest zoom is 200 %. Past the preview size, SpektraLab makes a full-size render for the part you are looking at. This can take a moment on a large file.

### 6.8 The histogram

The histogram heads the column in Develop and Edit. It shows the picture as it is shown, with red, green, blue and luma channels, drawn as Capture One draws it, and you can fold it away. With Enable HDR on, the plot goes on past SDR white into the HDR range.

### 6.9 The Layers card

Under the histogram, in Develop and Edit, is the **Layers** card. Its rows say what the controls below are about, and the row you pick stays picked when you switch between Develop and Edit. Click the card's title to fold it; the fold is kept for both modes.

- **Film** is always the first row: the picture as a whole, and the column as described in this section.
- **A single photograph** lists its mask layers under Film (section 9).
- **A half-frame pair** lists **Film**, **Left frame** and **Right frame** (**Top frame** and **Bottom frame** when the pair is turned; section 10).
- **A double exposure** lists **Film**, **Top** and **Bottom** (section 11).

Pick a row other than Film and the column becomes that row's own page, with one row at its foot leading back to Film. **↑** and **↓** move between the rows while the column is shown.

---

## 7. Crop, straighten, perspective

There are two crops, and they ask different questions.

- **Develop's crop** is the crop of the **negative**: the picture before the film (the page calls it **The picture, before the film**). The film, and the meter that sets the exposure, see only what you kept. By default (**Settings › Develop › Crop re-maps the frame** is off), a crop shows less of the same negative, so if the crop fills the picture its grain is enlarged with it.
- **Edit's crop** is the crop of the **finished picture** (**The finished picture**), after the print.

Press **C** (or the **Crop** button in the top bar) while you are in the mode you want. In the Library, **Crop** crops the chosen picture as Develop's crop.

The crop page has:

- **Aspect ratio**: **Freeform**, **Original ratio**, **Square**, and the usual ratios (3:2, 4:3, 16:9, 5:4, 7:5), with buttons to stand the crop upright or lay it down. The lock keeps the ratio.
- **Straighten**: an **Angle** ruler (up to 45°). You can also hold **⌘** and drag a line along something that should be level or upright.
- **Perspective**: **Vertical** and **Horizontal** rulers (up to 30), and **Guides**. A guide lets you mark two lines that should be level (**Horizontals**), two that should be upright (**Verticals**), or the four corners of something that should be a rectangle (**Rectangle**), then **Apply**.
- **Rotate & Flip**: **Rotate Left** and **Flip**.
- **Reset** puts the section back. **Done** keeps the crop.

With Film Edge on, the crop page shows the film's gate and you place the picture under it. Straighten and perspective still apply.

---

## 8. Edit

Choose **Edit** in the mode row. Edit works on the finished print, and it follows the pointer: there is no render job, because it is applied by the Mac's graphics chip on the developed picture. It never reaches back into the film or the paper, with two exceptions in **Lens** (8.2): Lens Correction and Soft Filter act before the film, so changing them develops the picture again. The histogram and the **Layers** card are at the top.

### 8.1 The tools

**Presets** is the first section of the column, above the tools. A preset keeps Edit's **Light**, **Curve** and **Colour** (the vignette is part of Light) under a name, and nothing else: masks, repairs, the crop and the settings that act before the film (Lens Correction, Soft Filter) are never in a preset.

- **+** (**Save Preset**) asks for a name and which groups to keep; beside each group it shows what the group holds now, and the groups you have not touched start unticked. A name already used offers **Replace**.
- **Click a preset to apply it.** Only the groups it holds are replaced, the others stay as they are, and it is one step of Undo, named **Preset: name**. The small marks after the name show which groups it holds (Light · Curve · Colour), and its tooltip says them in words.
- The star makes a preset a favourite: favourites stand first, in the order you starred them, then the others by when you last used them. The "···" on a row has **Rename**, **Update with Current Settings** (its groups taken again from the open picture) and **Delete**; **Undo Delete** stays offered until you leave the column.
- A preset made by a newer SpektraLab is listed, dimmed, as **Made by a newer SpektraLab**, cannot be applied, and is kept exactly as it is. A preset cannot be applied to a picture an export is writing; try again when the export is done.

LUT will be released in future versions.

The column is one list of tools, each a section that folds. Click a tool's title to open it or fold it away; any number can be open at once, and the column scrolls. Drag a tool's title up or down to move it (or use **Move Up** and **Move Down** in its menu). The order and which tools are open are remembered. A tool's title shows a dot while the tool holds something, and ↺ to put it back to zero.

| Group | Tools |
|---|---|
| **Light** | **Brightness** (Brightness and Exposure), **Contrast**, **Tone** (**Highlights & Shadows** or **Whites & Blacks**, chosen from the title's menu), **Lens** (8.2) |
| **Curve** | **Curve** |
| **Colour** | **HSL**, **Channels**, **Colour Wheels**, **Vibrance**, **Saturation**, **Temperature** (Temperature and Tint) |

- **Curve**: a **Point** curve or a **Parametric** one (chosen from the title's menu), on **Luma** or on **Red**, **Green** and **Blue** separately. Click the curve to add a point; select a point and press Delete to remove it. **Reset Channel** puts one channel back.
- **HSL**: choose a colour (red, orange, yellow, green, aqua, blue, purple, magenta) and move its hue, saturation and light.
- **Channels**: a mixer for the red, green and blue outputs.
- **Colour Wheels**: wheels for the highlights, midtones and shadows, with a **Luminance** slider, and a master.
- **Temperature**: while it is open, its eyedropper (**Neutral grey**) sets Temperature and Tint from a click on something grey in the picture.

### 8.2 Lens

**Lens** holds three parts, top to bottom.

**Lens Correction.** The lens's distortion, for a RAW photograph. A JPEG or HEIF, a half-frame pair, a double exposure, or a picture whose original is not on this Mac shows one line saying why instead. A RAW picture starts with it on, set to correct automatically.

- **Profile** chooses who corrects. **Manufacturer Profile** (the default) corrects automatically: with the default you set for this camera, if you set one (below); otherwise with macOS's own profile of the lens, where macOS has one and it really changes the picture; otherwise with the lens data inside the file, where the file carries it (Sony ARW files do; so do Olympus and OM System ORF files, used when the RAW decoder is LibRaw); otherwise with an installed lens profile whose lens name is the photograph's own, or, for a camera whose files name no lens (a fixed-lens camera such as the OM System TG-7), the one installed profile made for exactly this camera make and model. The menu then lists the installed profiles recommended for this photograph, and every installed lens under its maker, so you can choose one yourself, for any camera. With no profiles installed, it offers **Install Lens Profiles in Settings…**. **Add .lcp File…** adds a single Adobe lens profile (`.lcp`) and chooses it. **None** turns the correction off.
- **Hide Distorted Areas** enlarges the picture just enough to hide the empty corners the correction leaves.
- **Distortion** (0 to 100, 100 by default) sets how much of the distortion is corrected; 0 is the lens as it drew.
- **Light Falloff** is shown greyed: SpektraLab does not correct a lens's vignetting in this version.
- **Chromatic Aberration** is shown greyed in this version, and the line says why: where macOS corrects, SpektraLab adds no correction of its own; the readings of the colour-fringe data in Sony and Olympus files and in Adobe profiles were measured and did not verify (one made a fringe that was not there), so none is applied.
- **Make Default for This Camera** (or **…and Lens**, when the file names its lens) is in the Profile menu while an installed profile is in effect: every photograph from this camera (and lens) then uses it when set to Manufacturer Profile, before macOS's or the file's own correction. **Remove This Camera's Default** takes it away. The default is kept with SpektraLab's lens library and survives a relaunch.
- A line under the controls says who corrects, for example "Corrected by macOS's profile of this lens." or "Not corrected: no profile of this lens on this Mac."

Where macOS corrects the lens, its correction is applied as it is, and Distortion and Hide Distorted Areas are greyed. Where the file's own lens data or an installed profile corrects, they are live.

**With the LibRaw decoder** (Settings › Develop › RAW decoder), macOS's correction does not apply. Olympus and OM System ORF files are then corrected from the distortion data the camera writes into the file (the same geometry macOS gives them with Apple's decoder, to a fraction of a pixel); a TG camera's Microscope mode is not corrected, because its data could not be verified. Other cameras use the file's own data or an installed profile, and the line says when nothing matches.

**To give several photographs the same lens choice**, open one and set its Lens Correction, then **Copy Settings** with the **Lens Correction** group ticked, choose the photographs in the Library and **Paste Settings** (6.3).

**No lens profiles ship with SpektraLab.** If an Adobe application such as Camera Raw, Lightroom or Photoshop has installed its lens profiles on your Mac, **Settings › Develop › Lens Profiles** can read them into SpektraLab's own lens library (section 15). Where nothing on this Mac has a profile of your lens, the photograph is not corrected, and the line says so.

**Vignette.** The corners darkened, with its **Vignette** amount and **Midpoint**. It is applied to the finished picture, as the other tools are.

**Soft Filter.** A diffusion filter in front of the lens: **Off**, **Black Mist**, **White Mist**, **Glimmer** or **Bloom**, and a **Strength** in five steps from 1/8 to 2 (1/2 by default). It works on the light before the film, so it develops the picture again.

The ↺ of Lens puts back all three parts.

### 8.3 Crop and copying

Edit's crop is the finished-picture crop of section 7. **Edit, as a copy group:** Light, Curve and Colour are groups in Copy Settings, and Lens copies the soft filter (section 6.3).

Because Edit follows the print, a very large move can clip highlights or shadows that the print had held. Move it by small amounts and watch the histogram.

---

## 9. Mask layers

A **mask layer** changes one part of a single photograph: a mask says where, and the layer's own adjustments say what. Mask layers are listed in the **Layers** card (6.9), under **Film**, newest first, and work in Develop and Edit alike.

### 9.1 Making a layer

The card of a single photograph has, under its title:

- **Subject**, **Background** and **People**: macOS finds the subject, the background, or the people in the photograph, and a new layer is made with that mask. **People** opens a menu with **All People** and each person found (the row under the pointer lights that person on the picture). While macOS looks, the button reads **Finding**. Where this Mac cannot find subjects and people, the buttons say so.
- **The tools**, in one row: **Brush**, **Heal**, **Clone**, **Linear Gradient**, **Radial Gradient** and, set apart, **Eraser**. Click one to pick it up, click it again to put it down (**Esc** also puts a mask tool down). **Brush** and the gradients draw a mask: with **Film** picked, the first stroke or drag makes a new layer; with a mask layer picked, it adds to that layer's mask. **Heal** and **Clone** repair the photograph (9.5). **Eraser** takes away from the picked mask layer's mask, and is greyed until a mask layer is picked. At the end of the row the brush in your hand shows its size; click it for **Size**, **Hardness** and **Flow**.
- **+** (**New Layer**) makes a layer with an empty mask and puts the **Brush** in your hand for it, unless a gradient or the eraser is already there. **−** (**Delete Layer**) removes the picked layer. Undo brings it back.

Under the list are the picked layer's own controls. For a mask layer: **Opacity** (0–100 %), **Combine Masks** and **Refine Mask…**.

A layer is named for how it was made (for example "Subject 1", "Gradient 1", "Brush 1"); double-click its name to rename it. Its eye switches it off and on. Its menu (secondary click, or the ⋯ at the end of the picked row) has **Rename**, **Duplicate Layer**, **Show Mask**, **Show Mask Alone**, **Invert**, **Work on Finished** (or **Work on Scene**) and **Delete Layer**.

### 9.2 Drawing on the picture

- **Brush** and **Eraser**: the pointer is the brush's circle. A drag paints (or erases), and one press-to-release is one step of Undo. Hold **⌥** for the other of the two; **⇧**-click draws a straight stroke from the last point. The pill at the start of the tool row names the tool and opens its **Size**, **Hardness** and **Flow**. **[** and **]** make the brush smaller and larger, **⇧[** and **⇧]** softer and harder.
- **Linear Gradient**: drag from where the effect is full to where it ends. Its three lines (the 100 % line, the middle line and the 0 % line) stay on the picture while the tool is out and that gradient is chosen; drag the middle one to move the gradient and an end to turn and stretch it (⇧ for 15° steps).
- **Radial Gradient**: drag an ellipse out from its centre (⇧ for a circle). Drag the centre to move it and the handles on the outer line to set its size (⌥ moves both radii together); the handle on the inner ring sets how soft its edge is.
- **Delete** removes the chosen part of the mask; with no part chosen, it deletes the picked layer.

**Seeing the mask.** The mask shows itself in red while you make or change it. **M** (or **Show Mask**) keeps it shown or hidden. **⌥M** (**Show Mask Alone**) shows the picked layer's mask alone, white on black. Neither is ever exported.

**Combine Masks** adds a part to the picked layer's mask: choose how it joins (**Add**, **Subtract** or **Intersect**), then **Subject**, **Background**, **People** or a tool. A found mask is joined at once; a tool keeps that join until you put it down. **Refine Mask…** sets the mask's **Feather**, and shows the mask alone while it is open. The layer's page also has **Invert**.

### 9.3 Scene and Finished

Each layer works in one of two places, chosen under **Works on** at the top of its page:

- **Scene**: "Changes the light reaching the film. The film develops again." Its adjustments are **Exposure** (−4 to +4 EV), **Temperature** and **Tint**: the light of that part of the scene, before the film, as a darkroom printer would dodge or burn it.
- **Finished**: "Changes the finished picture. The film and print stay as made." Its adjustments are Edit's **Brightness**, **Contrast**, **Tone**, **Vibrance**, **Saturation** and **Temperature**, in that part of the picture only.

A new layer works on Scene when you make it in Develop, and on Finished when you make it in Edit. Switching a layer to the other place keeps its mask, name and opacity, and its adjustments start again from zero (Undo takes the switch back). A photograph holds up to 8 layers of each kind.

The page's foot leads back to **Film**: film, paper and effects belong to Film, and so do curve, wheels, HSL, channels and lens.

### 9.4 Good to know

- Mask layers are for single photographs. A half-frame pair or a double exposure has none, and its card says so.
- Mask layers are not copied with Copy Settings, and neither an edit combination nor a preset keeps them.
- If you change **Lens Correction** after making a mask, the layer is marked: "Lens correction changed: the mask may have moved." **Find Again** (for a found mask) finds it again on the corrected picture; **Keep As It Is** keeps it where it is.

### 9.5 Repair layers: Dust and Scratches

A **repair layer** takes dust spots and scratches out of a single photograph. Click **Heal** or **Clone** among the tools of the **Layers** card: the photograph's repair layer is picked, or one is made if it has none. (An empty layer you have just made with **+** becomes the repair layer; a layer that already holds a mask or an adjustment is never changed.) The repair layer is listed in the card with its eye and the number of repairs it holds. The tool says what the next repair does: **Heal** blends a nearby part of the photograph into the place; **Clone** copies a part you choose exactly as it is. Under the list you choose what the pointer lays, **Dust** or **Scratches** (for a clone they are called **Spot** and **Stroke**):

- **Dust**: spots. On the layer's page below, **Find Automatically** looks for dust on the photograph and marks every spot it finds; **Sensitivity** (0–100, 50 at first) finds more or fewer. A click on the picture adds a spot of the **Size** set there.
- **Scratches**: thin lines, such as hairs and scratches on a scan. **Find Automatically** looks for them; a drag along a scratch adds one by hand.

Every repair is outlined on the picture while the layer is picked: a ring for a spot, a band for a scratch. Click one to pick it (it turns to the accent colour) and press **⌫**, or click **Delete Repair**, to remove it. **Show Outlines** off shows the picture without them. While a repair is picked, **Kind of repair** on the page changes it between **Heal** and **Clone**; the tools in the card only choose what the next repair is. Each act is one step of Undo.

**Moving a repair and its source.** The picked repair shows where its pixels come from: the same outline in white with a small cross, joined to it by a line. Drag the source to take the pixels from somewhere else; drag the repair to move both. (With **Scratches** or **Stroke**, drag them by the dot and the cross.) A source cannot reach outside the picture: it turns red and says **Outside the picture**, and goes back when you let go. **Choose Source Automatically** picks one for you again.

**Clone** has two more controls: **Feather**, how soft its edge is, and **Opacity**. With a repair picked, the controls change that repair; with none picked, they are for the next one. Until a clone is developed, the picture shows a preview of it, made from the picture already on the page; the developed one has the film's own grain.

While a repair layer's page is open, each repair is saved and outlined at once, but the film is not developed again for it, so a run of clicks stays quick. The line under the picture says how many repairs are not developed yet, and **Develop Now** at its end develops them while you stay on the page. Leaving the page develops them once: picking **Film** or another layer, opening another photograph, switching to **Edit** or **Library**, or opening **Export**. An export always includes every repair, developed or not.

Good to know:

- Repairs are made on the scene, before the film, so the film's grain develops over the repaired places and they do not show as smooth patches. Each repair is filled from a nearby part of the same photograph, blended at its edge; where nothing nearby matches, it is filled from its edge alone. A clone is not blended.
- Repairs are made in order, and each one works on the picture as the ones before it left it: first what was found automatically, then yours, in the order you made them. So you can clone from a place whose dust is already healed, or heal the edge of a clone.
- If you crop the picture so that a clone's source is cut off, the clone copies nothing until you move its source.
- **Find Automatically** looks on plain ground (a sky, a wall, a scan's clear base), where dust shows. It does not look on busy texture, in deep shadow, or for spots larger than about half a percent of the picture's long side, and it can mistake a star or a small highlight for dust: delete those with a click. Finding again replaces what was found before and keeps what you added by hand.
- Repairs stay where they were made. If you change **Lens Correction** afterwards, the layer is marked; **Keep As Is** in its menu clears the mark.
- **Copy Settings** has a **Repair** group (not ticked at first). It copies the repairs where they are, which suits sensor dust on photographs from the same camera; for a scan, use **Find Automatically** on each frame.
- Repair layers are for single photographs; a half-frame pair or a double exposure has none.

---

## 10. Half-frame pairs

A half-frame camera puts two exposures on one frame of 135 film, and so can SpektraLab. A **half-frame pair** puts two pictures on one strip of film. Each has its own exposure, white balance and print.

**To make one:** choose one or two pictures in the Library, then choose **Combine › Half-Frame Pair** in the bar or in the picture's menu. With two, the pair appears in the Library as a picture of its own (a "Half-Frame Pair"); the picture you chose first is the left frame. With one, SpektraLab asks you to choose the second.

**Choosing the second frame.** The second exposure of a half frame is nearly always beside the first, so the sheet that asks for it opens on the folder you were browsing (**This Folder**), or the album or import you were in (**This Collection**), in the Library's order and scrolled to the first picture, which is dimmed and marked **This picture**. From All Images it opens on the first picture's own folder. **Entire Catalog** (**Entire Session** in a session) shows every picture of the catalog. The Library's search and filters do not hide anything here. Pictures you have never opened in Develop can be chosen. **Add Frame** and **Replace** on a pair's frame use the same sheet, opened beside the pair's other frame.

**Dragging a picture in.** Drag one picture from the Library's grid (in any mode) onto a pair's empty half: on the picture in Develop, or onto the empty row in the Layers card. The half shows a white frame and **Drop to fill the left half** (or right, top, bottom) while the picture can go in; otherwise it says why: more than one picture, a pair or a double exposure, a picture that is not connected, or one from another catalog. A filled half takes no drop. **Undo** takes the picture out again. A drag from inside SpektraLab never opens the import page.

**The pair's page.** Develop opens on the pair. The **Layers** card (6.9) picks what you are editing: **Film**, **Left frame** or **Right frame** (**Top frame** and **Bottom frame** if the pair is turned). Film & Paper and the effects belong to the film (both frames share one piece of film). Pick a frame's row for that frame's own page: its exposure, white balance and print, and its photograph, with **Replace** and **Remove** (also in the row's menu as **Replace Photograph…** and **Remove Photograph**).

In **Format**, with **Film** picked, a pair has its own panel:

- **Film Edge** and **Date Back** are an on/off choice for the whole strip. A pair on its strip is two half frames, each 18 × 24 mm, one millimetre apart.
- **Camera**: **Level** or **Turned**, and the **Spacing** between the frames.
- **Add Frame**, **Replace Frame**, **Swap the Two Frames**.
- A frame's exposure can apply to **This frame only**, or to the frame **+ Film**. Its meter can be on or off.

**Arrange.** With a frame's row picked, **Crop** (**C**) opens **Arrange** for that frame: drag the picture to move it in its half, and set its **Zoom** (1.00× to 4.00×), **Turn 90°** or **Reset**. It develops on film when you stop. **Done** (Return) keeps it, **Cancel** puts it back.

An empty hole is unexposed film. Fill both holes to export the pair. A pair never owns its pictures: if you remove a picture from the library, its hole in the pair shows as missing, and the pair cannot be exported until you replace it.

---

## 11. Double exposures

A **double exposure** puts two photographs on the same frame of film: their light adds on the negative, and the film is developed and printed once.

**To make one:** choose one or two photographs in the Library, then choose **Combine › Double Exposure** in the bar or in a picture's menu. With two, the photograph you chose first is the **Bottom** exposure, the one that sets the frame's size and shape and its date; the menu names which goes where. With one, SpektraLab asks for the second exposure. The same photograph twice makes a mirrored double, its top flipped. The double appears in the Library as a picture of its own. A pair or a double cannot be combined again.

**The Layers card** lists **Film**, **Top** and **Bottom**.

- **Film** picked is the column as for a single photograph. Film & Paper, the print, the curve, the effects, the film edge and the Date Back belong to the whole: one film, one negative. Decode's white balance offers **Top** and **Bottom**, because white balance belongs to each exposure. Format starts with **Double Exposure**, which has **Swap Top and Bottom**.
- **Top** or **Bottom** picked is that exposure's own page: **Arrange**, its **Exposure** (under **Advanced**, with its meter), its photograph's white balance ("White balance is written to this photograph in the library."), and its photograph, with **Replace** and **Remove** (in the row's menu, **Replace Photograph…** and **Remove Photograph**). The photograph the double began with cannot be replaced or removed: Swap Top and Bottom moves it.
- **Balance**, in the card, sets the top's share of the light, from 10 to 90 % (50 by default; double-click puts it back). The frame's total light stays the same, and the picture develops as you drag.
- **The eye** on a row (or **Show Alone** in the row's menu) shows that exposure as it develops by itself. It is only a view: an export is always the double, and **Show Both Exposures** goes back.
- **Arrange** places the picked exposure in the frame: drag it, **Zoom** (1.00× to 4.00×), **Turn 90°**, **Flip Horizontally**, **Reset**. "It develops on film, at Balance, when you stop." **Done** (Return) keeps it, **Cancel** puts it back. **Crop** (**C**) in Develop opens it too.
- In Edit, Edit's tools work on the whole film. Edit's crop crops the finished double.

**An empty layer** is unexposed film: the frame develops with the other exposure's light alone. A double with an empty layer is not exported. Pressing Export says why ("Fill both exposures to export the double exposure."), with **Add Exposure…** to fix it; in a batch, that picture is skipped and named. A double never owns its photographs: one removed from the library shows as missing until you replace or remove it.

---

## 12. Edit history

Every change to a picture's edit is a step of its **edit history**, kept on this Mac, so **Undo** and **Redo** still reach back after SpektraLab quits. Each picture keeps up to 256 steps; past that, the oldest go and the history starts from **Earlier edits**. Each variant has its own history.

**The Edit History page.** Choose **Edit History…** in a picture's menu (with one picture chosen), or in the **Edit** menu under Undo and Redo for the picture in front. The page lists the steps newest first, each with its time and what it changed, and where it was made (for example in Develop, by a paste, an edit combination or a preset, or by an agent). The current step has a dot; steps you undid are dimmed. At the foot is **Original**, the edit as it began.

- **Go to This Step** (or double-click a row) goes back or forward to that step, the same as pressing ⌘Z or ⇧⌘Z that many times. The steps after it stay until you make a new edit. With the picture open in Develop, the picture follows; otherwise its preview is developed again. While the picture is being exported, it waits until the export is done.
- **Clear History…** clears this picture's history, after asking. The edit stays as it is and becomes the history's Original.

**Settings › Storage › Edit History** shows how much space the histories take, and **Clear All…** clears every picture's history after asking. Every edit stays as it is.

---

## 13. Export

Open Export with the **Export** button in Develop and Edit's bar, the Library sidebar's **Export** button, a picture's menu, or **⇧⌘D**. Export takes the pictures chosen in the browser, in the grid's order. With fewer than two chosen, it takes the open picture.

The page has the controls at the left and a preview at the right (the Library's viewer and cells).

### 13.1 Recipes

A **recipe** is a named set of: format, quality, size, colour space, how the files are named and where they go. SpektraLab starts with five:

- JPEG · sRGB
- JPEG · Display P3
- HEIF · Display P3
- TIFF 16-bit · ProPhoto
- PNG · sRGB

The chips at the top of the page choose a recipe. **＋ New** saves the current settings under a name (leave the name empty and the recipe is named for what it makes). You can rename, change or delete recipes there and in **Settings › Export**.

### 13.2 The controls

- **Format.** **JPEG**, **HEIF**, **PNG** or **TIFF**. JPEG, HEIF and PNG are written at 8 bits per channel, TIFF at 16.
- **Size.** **Full size** (the original's own size), **12 MP**, a **Long edge** in pixels, or a **Short edge** in pixels. It is never larger than the original. Every size is developed again from the original, so an export is never an enlarged preview. If the original is not connected, only the preview size is offered, and the file is named with `_preview`. A very large file that your Mac cannot develop in full is made smaller and labelled so, never passed off as full.
  - **Print size** (2.5.0): type the print's two measures and choose **cm** or **in**. The picture is fitted inside them keeping its shape, and the measures turn to the picture: 10 × 8 in holds a landscape picture 10 in wide and a portrait one 10 in tall. Leave one field empty to leave that side free; with both empty the page says so and Export waits. The line under it says what you will get: the pixels, the megapixels and the PPI. The file is never enlarged: if the picture has fewer pixels than the print asks for, the file keeps its own size and is tagged with the lower PPI at which it prints at the size you asked (the line says "The original is smaller" and gives that PPI). Switching between cm and in never changes a measure.
  - **Resolution** (2.5.0): a PPI (72 to 1200, 300 at first) and a switch. On, the file records that resolution, so a print dialog or a layout app sizes it; off, the file records none, as every export before 2.5.0. With **Print size** the switch is on and locked, and the PPI is the print's. JPEG, HEIF, PNG and TIFF all carry it.
- **Colour.** **sRGB**, **Adobe RGB (1998)**, **Display P3** or **ProPhoto RGB**. SpektraLab converts once, from its working space into the space you choose, with gamut compression rather than clipping, and the file carries that space's profile.
- **Quality.** A slider from 1 to 100, for JPEG and HEIF. PNG and TIFF keep every value, so the row says "lossless". (In **Settings › Export** a recipe's Quality is 100, 95, 90, 85, 80 or 75.)
- **File size.** About how large the file will be, for the picture shown (with several pictures, the row says which).
- **Save to.** **Files** or **Share**.
  - With **Files**, choose the **Folder** once. SpektraLab remembers it. Each file is named as **Naming** says, with the format's extension. If that name is taken, the new file is named with "-2" and nothing is overwritten.
  - With **Share**, the finished files are handed to the Mac's share sheet at the end.
- **Naming.** The parts of the file's name: **Original Name**, **Film**, **Paper** and **Date**. Click a part to put it in the name or leave it out (at least one stays), and drag a part onto another to change the order (or use **Move Earlier** and **Move Later** in its menu). **Separator** is `_`, `-` or **Space**. **File name** shows the name the picture shown will get. By default a file takes the original's name. The second and later variants of a picture get `-2`, `-3` at the end (4.7).

### 13.3 What colour spaces mean in practice

- **sRGB** is the safe choice for the web and for sending to people. It is the smallest.
- **Display P3** is what recent Mac displays show. Good for viewing on Apple screens.
- **Adobe RGB** is for some printers and workflows that ask for it.
- **ProPhoto RGB** is the widest, and is SpektraLab's working space. Use it with **TIFF 16-bit** if you will grade the file further. In 8 bits, ProPhoto's steps are wide, and smooth tones (a sky) can band, so the page warns you.

The **preview** on the Export page follows the recipe's colour space. Switch a recipe from Display P3 to sRGB and the preview is proofed into sRGB, so you see what the sRGB file will look like before it is written.

For SDR proofs, choose **Preview colour differences (ΔE00)** to see a sampled comparison against the edited preview, or **Show out-of-gamut colours** to find colours outside the selected output space. You can show one overlay at a time. **Choose printer ICC…** lets you preview an appropriate printer and paper profile. These controls leave the saved edit and exported pixels alone.

### 13.4 Running a batch

Press **Export**. Each complete file moves into place after a temporary copy has been written and checked. On supported Macs SpektraLab remembers the Mac’s capabilities and checks available memory and temperature as it works.

- **Also export** adds a second format for JPEG and TIFF delivery. With a JPEG file size limit, Quality is the lowest acceptable quality. If no complete JPEG fits, the app reports that file as unsuccessful.
- **Exclude photos with missing LUTs** holds back files that need an unavailable active table. Restore the same LUT, leave the edit unchanged and choose **Retry with restored LUTs in original folder**. Existing successful files stay in place. For Share, start a fresh export.

- **Stop** leaves the finished files whole.
- A picture that cannot be exported (the file is missing, the disk is away, or it cannot be read, or a double exposure has an empty layer) is named on its line, and the others go on.
- The export keeps running if you close the page. Keep SpektraLab open until it is done.
- **Show in Finder** opens the folder at the end.
- SpektraLab can reuse a matching full-size render or a recently completed, identical JPEG or TIFF. Edits and output settings are checked again. Exports that use random grain or glare get a fresh render.

### 13.5 Print Layout (2.5.0)

The switch at the top of the Export page's column is **File | Print Layout**. **File** is everything above. **Print Layout** places each picture on a sheet of paper and writes the sheet as a print-ready **JPEG** or **TIFF**, always without HDR, with its colour profile and its resolution, so a print dialog or a lab prints it at its size. One sheet a picture: **Export Sheet**, or **Export 3 Sheets** for three pictures, with the same progress, **Stop** and lines as a batch (13.4).

- **Print recipe.** A whole layout under a name: **A4**, **Letter** and **8 × 10 in** come with the app (10 mm margins, no border). **＋ New** saves the current layout; a chip's menu updates, renames or deletes it. Print recipes are kept apart from export recipes and from your pictures' edits.
- **Paper.** A5, A4, A3, A3+, Letter, Legal, Tabloid, 4 × 6, 5 × 7, 8 × 10, 11 × 14 and 13 × 19 in, or **Custom** (two measures).
- **Orientation.** **Auto** turns the sheet to the picture; or upright, or on its side.
- **Margins.** Top, left, bottom and right, in **mm**, **cm** or **in** (the link keeps the four equal): the paper left bare around the picture's place.
- **Photo border.** 0 to 50 mm of white round the picture, inside the margins.
- **Placement.** **Fit** shows the whole picture; **Fill** covers its place and cuts what overflows (the line under the sheet says how much). **Position** (the 3 × 3) says where the picture stands, or which part is kept.
- **Resolution.** The sheet's PPI. **Format**, **Quality**, **Colour**, **Naming** and **Save to** are the File page's.

The preview is the sheet as it will be written: the picture as the canvas has it (crop, turn, film edge, date back, Edit and watermarks), and **Show guides** draws the margins and the border's edge (never written). Under it, the paper and its pixels, and the picture's size on the paper. A picture with fewer pixels than its place asks for is drawn at its own pixels scaled up, and the line says its real PPI in red. Margins and a border that leave no room are refused, the reason said and every value kept; a sheet larger than your Mac can make (13 × 19 in at 1200 PPI, for one) is refused the same way.

---

## 14. Light Table

The Light Table is a light pad, seen from above, with your developed frames on it at their **true size in millimetres**. It is for looking, arranging and comparing films the way you would on a real one.

**Opening it.** Click **Light Table** in the shared bar (this puts the chosen pictures on it), press **P** in the Library with pictures chosen, use **Put on Light Table** in a picture's menu, or choose **Go › Light Table** (⇧⌘L).

**What can go on it.** Only pictures that have been developed in SpektraLab and have a film size on record: a picture with Film Edge on, or a half-frame pair. A picture with no film size is not put on it. The Add page says so. The table holds up to 99 films.

**The bar.**

- **Drag** or **Click** (keys **D** and **C**). In **Drag** mode you drag a film to move it. In **Click** mode you click a film to pick it up and click again to put it down; **Esc** puts it back, and dragging just outside a corner turns it (⇧ for 15° steps).
- **Loupe** (L): a lens magnifying what is under the pointer.
- **−**, **Fit**, **+** (the keys **−**, **0**, **=**): zoom out, fit the table to the window, zoom in.
- **Actual Size** (1): shows films at their real size on your display. This needs a display that reports its size.
- **Table Size** and **Table Orientation**: A4, A5 or A6, portrait or landscape. A film keeps its own millimetres on every size.
- **Tidy Up**, **Random**, **Scatter** and **Take All Off**.
- **Undo**.
- **Share**: make a picture of the table to share, as a **Poster** or a **Contact Sheet**.
- The rail (⌥⌘0) at the right lists the films on the table. **Add Photos** opens a page that looks like Import, where you choose frames to lay down. **Spread Out** tidies; **Clear** takes everything off.

**On a film** (secondary click, or the keys): **Rotate Right** (R), **Rotate Left** (⇧R), **Take Off** (Delete). The arrow keys move the chosen film 1 mm (with ⇧, 10 mm). Return opens it in Develop.

Look closely at a film (**Look Closer**, **Zoom to Film**) and SpektraLab reads the full-size render, making one if it has none.

---

## 15. Settings

Open Settings with **⌘,**, the "···" menu, or **+ › Settings**. It is a full-window page with eight sections: General, Appearance, Library, Develop, Export, Watermarks, Storage and Diagnostics. **+ › Library Settings** opens it on Library.

### General

- **Language.** English, 简体中文, 繁體中文 or 日本語, each named in itself. SpektraLab changes at once. Things macOS shows itself, such as a Finder panel, follow the next time the app opens. The first time you start the app it takes your system's preferred language.
- **Keyboard.** **Space bar**: **Hold to show the original** (the default) or **Press to switch**, each press switching between the original and the develop (6.4).
- **Agents.** **Allow agents to use SpektraLab**, off by default. See section 16. Below it are the command line and MCP server commands for this copy of the app, and **Copy MCP Configuration**.
- **Updates.** **Check for updates automatically** (on by default) and **Check Now**. See section 18.
- **About.** **Version**, **Licences and credits**, and **Supporters**, which opens its own page.

### Appearance

**Mode** (**System**, **Light** or **Dark**), **Background** (a colour for each mode, with **Use Default**), and **Interface scale** (80 %, 100 %, 120 % or 150 %). The scale applies to every page at once.

### Library

Your catalogs, sessions and folders (this section was **Sources** before 2.5.0; the **+** menu below the Library sidebar has **Library Settings**, which opens it). Each shows its kind, its path, its status (**Connected**, **Not connected**, **Capture One is writing to it: read again in a moment**, or **Open in another SpektraLab**) and image count, and **In the Library** on the one the Library shows. **Open** selects it and goes to the Library; a source that is not connected cannot be opened, and its status line says why. The **···** menu (also on a secondary click) has **Open**, **Show in Finder**, **Read Again**, for a Capture One catalog **Copy to SpektraLab Catalog…**, for a copy **Update from Capture One**, and **Remove from List**, which deletes nothing on disk. A catalog copied from Capture One shows "Copied from … · updated …" with **Update Now**. Every SpektraLab catalog and session that keeps folders in step lists them under **Folders kept in step**, with each folder's image count; a folder that is not connected is shown in red, with **Locate…**, which opens Locate Missing Originals for that folder (see 4.1). **Remove from List** leaves files where they are. Section 4.6 explains how confirmed deletion can move originals to macOS Trash.

If you used an earlier version of SpektraLab, your old library is offered as a catalog: **The SpektraLab Library Becomes a Catalog** (**Move into the Catalog**). No picture is moved, copied or deleted: the catalog reads each one where it is. **Not Now** puts it off until next launch, and **Move into a Catalog…** in Settings › Library offers it again.

### Develop

- **New frames.** The **Film** and **Paper** a new picture starts with, or **Last used**. The pair is always one a picture could have: choosing a film brings its own paper, and a paper of the wrong kind is refused. A picture keeps the pair it arrived with.
- **Develop.** **Preview size** (1,600, 1,920, 2,400, 2,560, 3,200 or 3,840 px on the long edge): the size every picture is developed at for the Library and Develop. It applies to pictures that arrive from now on. Larger sizes take more memory and disk: 3,840 px holds 2.25 times the pixels of 2,560 px, and about 0.6 GB more memory while a picture develops. **RAW decoder**: **Apple (macOS)**, the default and what every earlier version used, or **LibRaw**, an open-source decoder that runs in a process of its own (from 2.4.2). LibRaw reads some cameras macOS does not; its colour and highlights differ, so the same photograph develops differently, at about the same exposure. With LibRaw, macOS's own lens correction is not available (the lens database's and a file's own profiles are). A file LibRaw cannot read (an iPhone's ProRAW DNG, for one) is decoded by Apple's decoder, for that picture only, and everything about it says so: Develop's **Decode** section reads **Decoded by Apple's decoder: LibRaw cannot read this file.**, and its preview, its cache and its export are Apple's, so switching this setting to Apple later finds it already developed. SpektraLab remembers the answer for the file as it is; a file that is moved, renamed or changed, or a new LibRaw, is asked again. A LibRaw that could not run (its helper missing from the app, or stopped) is different: that is a broken installation, and the picture says **LibRaw could not decode this picture** and why, on the Export page with **Try Again**, and its export writes no file; it is never decoded by Apple's in its place (until 2.5.0 it was, and the picture was still called LibRaw's). Switching develops the open pictures again, and the Export page develops its pictures again if it is open. **Crop re-maps the frame** (off by default; see section 7). **Enable HDR by Default**, shown while a screen of this Mac can show HDR: what the pictures that were never switched follow. Switching Enable HDR on a picture sets it too (6.1).
- **Lens Profiles.** SpektraLab ships no lens profiles. This is its own lens library, which Edit › Lens › Lens Correction uses where macOS and the file have no profile of the lens (8.2). **Installed from Adobe** and **Added by hand** say how many lenses each holds, each with **Remove**. When an Adobe application has installed its lens profiles on this Mac, the page says how many it found, and **Install to SpektraLab** reads them into the library: it takes a few seconds and about 75 MB of space, you can keep working, and **Cancel** stops it. **Add .lcp…** adds one Adobe lens profile file. Nothing is downloaded: only profiles already on your Mac are read. The Lens Correction switch of 2.3 is gone: lens correction is each picture's own since 2.4.0.
- **Film Edge.** **Body**: the camera body every new film edge is shot through. **Another** picks a different one. A picture keeps the body it was given.

### Export

The recipes, edited in place: choose one, then change its **Name**, **Format**, **Size**, **Colour**, **Quality**, **Naming** and **Save to**. **New Recipe** and **Delete Recipe** add and remove. The ticked recipe is what Export opens with. Deleting a recipe does not touch files you already exported.

### Storage

How much space SpektraLab uses on this Mac, with a bar and a line for each part:

| Part | What it is | Safe to clear? |
|---|---|---|
| **Copied-in originals** | Files you chose to copy into SpektraLab. | **No.** They may be the only copy. Never cleared. |
| **Working copies** | Originals copied here to develop at full size. | Yes. **Clear Working Copies**. They come back when needed. |
| **Preview copies** | Previews of pictures that are in no library, and Develop's cards. | Yes, aged out by a budget you set. |
| **Previews of folders and Capture One** | Previews that SpektraLab keeps for linked folders and Capture One sources. | Yes, with **Delete Previews**. |
| **Full-size renders** | The full-size develop of the pictures you looked at last. | Yes. Oldest go first, past the budget. |
| **Thumbnails and cache** | Rebuilt whenever needed. | Yes. |

You can set a budget for **Working copies** (2, 5, 10, 20 or 50 GB), **Preview copies** (5, 10, 20 or 50 GB) and **Full-size renders** (2, 4, 8, 16, 32 or 64 GB).

**Edit History** shows how much space the pictures' edit histories take, with **Clear All…** (section 12). Up to 256 steps for each picture are kept on this Mac.

A catalog or session keeps the previews of its pictures inside itself (in `Cache/Previews`), like Capture One does, so they travel with it. **Delete Previews** removes the selected library's previews, for every Mac that opens it, and asks first. Edits are kept, and the previews are made again when needed. **Where** shows the folder SpektraLab keeps its data in, with **Show in Finder**.

### Diagnostics

SpektraLab keeps a log of how it runs. The log stays on this Mac for 7 days.

- **Export Log Zip** hands you the log files, to send yourself if you want to.
- **Show in Finder** shows where the log is.
- **What the log holds**: this Mac's model, macOS, language and region setting, memory, Low Power Mode and heat, and this build's settings; each develop and export (its size, how long it took, the memory it used, whether it finished); the app's memory as it runs; your library in numbers (how many frames, their sizes, the cameras, the storage); what you used (films and papers, settings changed, formats exported); and what went wrong (errors, crash reports). Every line carries the time and the Mac's offset from UTC.
- **Never in it**: your pictures, their file names, where they were taken, when a photograph in your library was taken, your name, your Apple Account.
- A build that includes a log server also has **Share the log with SpektraLab**, off until you turn it on. Without it, Export Log Zip is the log's only way out.
- **Privacy Policy** opens spektralab.app.
- **This build**: the version, the engine, and the memory budget a develop would be given now.

---

## 16. Agents: the command line and MCP

Other programs on your Mac, such as an AI agent, can use SpektraLab through a command line or an MCP server. Both talk to the running app, so they work on the same library you see.

### 16.1 Turning it on

Access is **off by default**. Turn on **Settings › General › Agents › Allow agents to use SpektraLab**. Read every time: with it off, every call is refused, even a listing.

When SpektraLab is not running, the first call opens it hidden and waits for it (up to 30 seconds).

### 16.2 The command line

The program is the app's own executable. Settings shows the exact path for your copy. For an app in Applications it is:

```sh
/Applications/SpektraLab.app/Contents/MacOS/SpektraLab cli tools           # the tools, with each one's JSON schema
/Applications/SpektraLab.app/Contents/MacOS/SpektraLab cli help
/Applications/SpektraLab.app/Contents/MacOS/SpektraLab cli <tool> '<json>' # one call
```

A call takes one JSON object, quoted as one word, and prints one JSON object. The exit code is **0** when done, **1** if it failed (the app could not be reached, an export went wrong), and **2** if it was refused (access off, a bad argument, a read-only source). A call is checked whole before anything changes, so a typo in an argument costs a refusal and not half a change.

### 16.3 The MCP server

`SpektraLab mcp` is a Model Context Protocol server on standard input and output (JSON-RPC, one message per line). In **Settings › General › Agents**, **Copy MCP Configuration** copies an `mcpServers` entry for this copy of the app, which you can paste into an MCP client's configuration.

### 16.4 The tools

A picture is named `"<source id>/<image id>"`, as `list_images` gives it.

| Tool | What it does |
|---|---|
| `list_sources` | The sources: id, name, kind, status, image count, whether read-only, and which is selected. |
| `open_source` | Select a source by id, or open one from disk by path (a catalog, a session or a folder). |
| `create_catalog` | Make a new `<folder>/<name>.spkcatalog` and select it. |
| `create_session` | Make a new session in a folder and select it. |
| `list_collections` | A source's collections, in the window's order. |
| `list_images` | The pictures of a collection, filtered (file name, minimum rating, colour labels) and paged (up to 500 at a time). Includes the film, paper and develop state. |
| `import_images` | Import files or folders into a catalog or session, by reference or by copy. |
| `trash_images` | Move pictures into their source's Trash collection. No file is touched. |
| `restore_images` | Take pictures out of the Trash collection. |
| `set_rating` | Set the star rating, 0 to 5. |
| `set_color_label` | Set the colour label (`none`, `red`, `orange`, `yellow`, `green`, `blue`, `pink`, `purple`). |
| `list_recipes` | The export recipes. The first is the default for `export_images`. |
| `export_images` | Export pictures with a recipe into a folder, each developed again from its original. Waits until the batch ends. |
| `list_stocks` | The films and papers by id, and the Digital Intermediate. |
| `list_luts` | LUT will be released in future versions. |
| `get_develop` | Read a picture's decode, film and print, Edit, and crop settings, including any saved film framing. |
| `set_decode` | Change decode settings: white balance (2,000–10,000 K) and lens correction, for RAW pictures only, and the Decode curve, for any picture. |
| `set_develop` | Change film, paper, exposure, frame size, and other Develop settings. `film_side` alone does not convert a preset to Custom. |
| `set_edit` | Change Edit adjustments, curves and colour controls. |
| `set_geometry` | Crop, straighten, turn, or flip. `print` (the default) crops the finished picture, including the film edge. `develop` crops the source or positions it in the film gate, which fixes the aspect. A crop and its aspect are in the picture's own axes, before turns and flips. Perspective is RAW Develop only. |
| `render_preview` | Return a small sRGB JPEG of the picture as an export would make it (an image block in MCP), not a file path. It is SDR, and carries none of the original's camera metadata, such as where it was taken. Set `include_base64: false` for dimensions and byte count only. |

A listing also selects what it lists in the window, so you can watch it work. There are no Light Table tools.

### 16.5 The safety rules

- **Trash only.** `trash_images` and `restore_images` move pictures in and out of a library's Trash collection. No tool moves a file to the system Trash, empties a Trash, or removes a file or a source. SpektraLab never deletes a file through this door.
- **Capture One is read-only.** On a Capture One source, an agent can set ratings and colour labels (SpektraLab's own, kept in the mirror) and nothing else is written.
- **Pairing rules hold.** A film is loaded, and a paper printed on, as the strips do: a slide is scanned, silver prints on silver, colour on colour. A paper that cannot print the film is refused.
- **While an export batch runs,** `set_decode`, `set_develop`, `set_edit`, `set_geometry`, `render_preview`, and `export_images` are refused, and `render_preview` waits for Develop with Defaults too. A refused call changes nothing and leaves nothing behind. The edit tools record changes in Edit History and support Undo.
- Originals are never written. `export_images` never replaces an existing file. `render_preview` accepts no output path, discards its temporary render, and preserves the last export result.
- The connection is a private socket in your own temporary folder, readable only by you.

### 16.6 A worked example

Make a catalog, import two files, rate them, and export. Set the path once:

```sh
SL=/Applications/SpektraLab.app/Contents/MacOS/SpektraLab

$SL cli create_catalog '{"name":"Spring walk","folder":"/Users/me/Pictures"}'
$SL cli import_images '{"paths":["/Users/me/Desktop/DSC0001.ARW","/Users/me/Desktop/DSC0002.ARW"]}'
$SL cli list_images '{}'
```

`create_catalog` also selects the new catalog, and `import_images` goes to the selected source and references the files where they are. `list_images` gives each picture's id, in the form `<source id>/<image id>`. Use those ids below:

```sh
$SL cli set_rating '{"images":["<source id>/<image id 1>","<source id>/<image id 2>"],"rating":4}'
$SL cli list_recipes
$SL cli export_images '{"images":["<source id>/<image id 1>","<source id>/<image id 2>"],"folder":"/Users/me/Desktop/Spring walk export"}'
```

`export_images` uses the first recipe unless you pass `"recipe": "<a name from list_recipes>"`. It makes the folder if it is missing, and a file name already there gets "-2".

---

## 17. Keyboard shortcuts

These are Capture One's default keys, with a few changed where the Mac already uses them. The keys without ⌘ are active when no text field has the keyboard.

### Everywhere in the main window

| Key | Does |
|---|---|
| ⌘, | Settings |
| ⇧⌘I | Import |
| ⇧⌘D | Export |
| ⇧⌘L | Light Table (Go menu) |
| ⌘B or ⌥⌘B | Show or hide the browser (the viewer beside the grid) |
| ⌘T or ⌃⌘S | Show or hide the left column |
| G | The grid takes the window |
| ⌥⌘V | The viewer beside the grid |
| F | Full screen |
| C | Crop |
| P | Put the chosen pictures on the Light Table |
| Y | Compare (Develop and Edit) |
| ⌘A / ⇧⌘A / ⌘I | Select all / none / invert |
| ⌘← ⌘→ | Previous / next picture |
| ⌘Home ⌘End | First / last picture |
| ← → | Previous / next picture in Develop and Edit; in the Library, move the choice |
| 0 to 5 | Rating |
| − \* + | Red, yellow, green label |
| ⌘C | Copy settings (with the groups last ticked) |
| ⇧⌘C | Copy settings, choosing the groups |
| ⌘V or ⇧⌘V | Paste settings |
| ⌘Z / ⇧⌘Z | Undo / Redo |
| ⌘R | Reset the current tab |
| F2 | New Variant |
| F3 | Clone Variant |

### Library

| Key | Does |
|---|---|
| ⌘1, ⌘2, ⌘3 (or with ⌥) | The Library, Filters and Info tabs |
| ⇧⌘F | The Filters tab |
| Return | Open in Develop |
| Delete | Remove SpektraLab's edit and preview of the chosen pictures (asks first) |
| Esc | Select none |
| ⌘+ / ⌘− | Larger / smaller thumbnails |
| ⇧ with the arrows | Extend the choice |

### Develop and Edit

| Key | Does |
|---|---|
| , | Fit the picture |
| . | Actual size (1:1) |
| ⌘+ / ⌘− | Zoom in / out |
| Space (held) | Show the original (or press to switch: Settings › General › Keyboard) |
| ↑ / ↓ | Previous / next row of the Layers card |
| Delete | Delete the chosen point on a curve; with a mask layer picked, remove the chosen part of its mask, or the layer |
| Return | Done, in Arrange |

### Mask layers (Develop and Edit)

| Key | Does |
|---|---|
| B / E | Brush / Eraser |
| M | Show or hide the mask (a mask layer picked) |
| ⌥M | Show the mask alone (a mask layer picked) |
| [ / ] | Smaller / larger brush |
| ⇧[ / ⇧] | Softer / harder brush |
| ⌥ (held) | The other of Brush and Eraser |
| ⇧-click | A straight stroke from the last point |
| Esc | Put the tool down |

### Light Table

| Key | Does |
|---|---|
| D or H, C or V | Drag mode, Click mode |
| L (or P) | Loupe |
| , or 0 | Fit |
| . or 1 | Actual size |
| = or +, − | Zoom in, zoom out |
| R, ⇧R | Rotate right, rotate left |
| Delete | Take the chosen film off |
| Arrows | Move the chosen film 1 mm (⇧ for 10 mm) |
| Return | Open the film in Develop |
| ⌥⌘0 | The rail |
| Esc | Put a picked-up film back |

The **Keyboard Shortcuts** menu in the menu bar lists the keys that are active on the page you are on.

---

## 18. Updates, versions and where your data lives

### Updates

Since 2.2.1, SpektraLab can tell you when a newer version is out. It never downloads or installs anything itself.

- **Check for updates automatically** (**Settings › General › Updates**, on by default): once, a few seconds after the app opens, SpektraLab asks for one small file at spektralab.app that names the latest release. Only that address is asked for. Nothing about you, your Mac or your pictures is sent.
- **Check Now** checks when you press it, and the line next to it says the result: for example "SpektraLab 2.4.0 is the latest version".
- When a newer version exists, the window says so and offers **Download**, **Release Notes** and **Later**. **Download** opens the link in your browser.
- To update, download the new DMG and replace the app.

**Version.** **Settings › General › About › Version** and **Settings › Diagnostics › This build** show the version you have.

Your edits are kept in a stable format. A library from an earlier 2.x version opens in 2.4.0 with its edits as they were.

### Where your data lives

- **Your catalogs and sessions** are where you put them: `<Name>.spkcatalog`, or a session folder with its `<Name>.spksession`. A catalog holds its database (`Library.spkdb`), its previews (`Cache/Previews`) and, if you chose to copy files in, an `Originals` folder. You can move or back up a catalog like any file; the previews go with it.
- **The app's own folder** is in `~/Library/Application Support/`, in a folder named for the app. **Settings › Storage › Where** has a **Show in Finder** button. It holds the list of your sources, the mirror of each Capture One catalog it has read, the catalogs SpektraLab made for linked folders and Capture One sessions, half-frame pair and double exposure recipes, the masks macOS found for your mask layers, the edit history (in `EditHistory`), the lens library (in `LensProfiles`), the full-size render cache, the log (in `Logs`) and your settings.
- **Your photographs** keep their original pixels. Edits live in the library. To recover a picture before deletion, use **Put Back** in SpektraLab Trash (section 4.6).

### What is safe to delete

- **Caches are safe**: thumbnails, full-size renders, working copies and previews. Deleting them costs time, never work, because they are made again. Use **Settings › Storage** to clear them or set budgets.
- **Do not delete** *Copied-in originals* in the app's folder (a copy may be the only one), your catalogs and sessions, or the app's list of sources unless you mean to start over. Deleting the edit history loses Undo's steps, not the edits; use **Settings › Storage › Edit History** for that.

---

## 19. Troubleshooting and FAQ

**The Library says "No catalog yet".**
You have not made or opened one. Use **+ › New Catalog…** or **Open Catalog or Folder…**.

**A Capture One catalog says "Capture One is writing to it".**
Capture One has the catalog open for writing, and SpektraLab will not read it while Capture One holds a journal. Wait a moment (or quit Capture One), then choose **Read Again**.

**A source says "Not connected", or a picture says "Not connected" or "Original missing".**
The disk or folder is not there. Connect the disk and use **Read Again**. Nothing in a disconnected folder changes, and pictures from it come back when it does. You can still edit a picture from its preview copy while its original is away. Export then offers only the preview size, and the file says so in its name.

**"Open in another SpektraLab".**
That session is open in another copy of SpektraLab. Close it there.

**A picture looks like the camera's JPEG, not a print.**
It has not been developed yet. Open it in Develop, or use **Develop Preview** in its menu. Importing and browsing develop nothing, so that a big library does not make the Mac work for nothing. Also check that **Apply Film Emulation** is on.

**A picture says "Preview out of date".**
Its edit changed after its preview was made (for example, a paste was stopped). Use **Develop Preview**, or open it.

**The white balance sliders are greyed.**
White balance works on RAW files only. A JPEG, HEIF or TIFF had its balance set by the camera. The page says so.

**The paper cards are greyed.**
Either the film is a slide (scanned, never printed), or the paper is the wrong kind for the film (silver on silver, colour on colour). The card's description says which.

**There is no Digital Intermediate card.**
It is offered for colour negatives only. Not for slides, and not for black-and-white films.

**Film Edge or a date face cannot be chosen.**
A format the chosen film was never made in, or a date face the format never printed, is shown but cannot be chosen. The page says why.

**Colours look different in sRGB or Adobe RGB on the canvas.**
That is Canvas Colour Space proofing the picture into a smaller space (section 6.6). It is only a view. Choose ProPhoto RGB or Display P3 to see the picture as made.

**A very large file was exported smaller than Full.**
If a file is too large for your Mac to develop in full, SpektraLab makes it smaller and labels it with the size it was developed at. It never calls a reduced picture full. **Settings › Diagnostics › This build** shows the budget a develop would be given now.

**Lens Correction says "Not corrected", or changes nothing.**
The line under Edit › Lens › Lens Correction says why. Lens correction is for RAW files. Where macOS has no profile of the lens and the file carries none, SpektraLab corrects only with a lens profile installed on this Mac: install the ones your Adobe software already put on this Mac in **Settings › Develop › Lens Profiles**, or add one with **Add .lcp File…**, then choose the lens in **Profile** if it is not matched by itself. Where macOS corrects, Distortion and Hide Distorted Areas are greyed, because macOS's own correction is applied as it is.

**Light Falloff is greyed.**
SpektraLab does not correct a lens's vignetting in this version. To darken or lighten the corners, use **Vignette** under Edit › Lens.

**A double exposure, or a half-frame pair, cannot be exported.**
One of its layers or holes is empty, or one of its photographs is no longer in the library. Export says which, and offers to add the missing photograph.

**Variants, mask layers or the eyedropper are greyed.**
A half-frame pair or a double exposure has no variants and no mask layers, and Decode's eyedropper works only on a RAW photograph, without Film Edge. A greyed item says why.

**Subject, Background and People say "not available on this Mac".**
Finding them is done by macOS, and this Mac cannot do it. Brushes and gradients still work.

**Does it run on an Intel Mac?**
Yes, from 2.3.2. Before that the engine refused to start on Intel Macs. It has been tested on a Mac mini 2018 with an AMD Radeon RX 590 eGPU; other Intel Macs have not been tried yet.

**Will it change my originals, or my Capture One catalog?**
Edits are kept in the library. A linked Capture One source stays read-only. In a SpektraLab catalog, session or linked Finder folder, confirming **Delete…** or **Empty Trash…** moves eligible original files to macOS Trash (section 4.6).

**An agent call was refused.**
Check that **Allow agents to use SpektraLab** is on. A refusal also happens when an argument is wrong, a source is read-only, or an export batch is running. The reply says which.

**Something went wrong and I want to report it.**
Use **Settings › Diagnostics › Export Log Zip** and send the zip. It holds no pictures, file names or places.

---

*SpektraLab 2.4.0. The SpektraLab engine is a C++/Metal implementation derived from spektrafilm by Andrea Volpato (GPL-3.0-or-later). Film and paper names are their owners' trademarks; they say which published data a profile was built from. Capture One is a trademark of Capture One A/S; SpektraLab is not affiliated with or endorsed by it.*
