//  writer.swift — how `tools/persisted_2.5.0/` was made: 2.5.0's own types writing what 2.4.2 does not know.
//
//  Compiles against the 2.5.0 line's sources only (9689b45d, `mac/2.5.0-2026-11-24`), never this tree's, which lacks
//  every name it sets; it is kept for what it shows, as `tools/persisted_fixture_writer.swift` is for 2.1.4's. The
//  folder's README has the command. **Never regenerate the fixture to make the check pass**: it is what 2.5.0 wrote.
//
//  Every value is synthetic (paths under /Volumes/Fixture, fixed UUIDs, fixed dates). Each file is written by the
//  2.5.0 code that writes it in the app — its stores (`PresetStore`, `ExportRecipeStore`, `ClipboardGroup.remember`),
//  its library coder (`StoredFrame(_:)` from a `LibraryFrame`, `LibraryPersistence`'s encoder settings), its edit's
//  coder — and carries every field 2.5.0 added to a file 2.4.2 also writes: Grain Softness, 色差, the LUT reference,
//  the repair layers (in an edit written whole: a history step, a clip; the library keeps them in `repairs.json`), the
//  crop reader's version, the print size with its ppi and resolution tag, and the three new Copy Settings groups.

import Foundation

@MainActor
@main
enum Writer {
    static let date = Date(timeIntervalSince1970: 1_764_000_000)

    static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "25000000-0000-4000-8000-%012d", n))! }

    /// An edit with every 2.5.0 field set off its default.
    static func edit(repairs: Bool) -> FrameEdit {
        var e = FrameEdit()
        e.params.effects.grainSoftnessUM = 3.5
        e.decode.lensCorrection = true
        e.decode.lensChromaticAberration = false
        e.adjustments.exposure = 0.25
        e.adjustments.lut = LUTReference(id: "5f2c0ddc9a7e41b3a1f0aa11bb22cc33dd44ee55ff6600112233445566778899", name: "Kodak 2383 D65",
                                         on: true, intensity: 80)
        if repairs {
            var layer = RepairLayer(id: id(901), name: "Repair 1", madeOn: MaskMadeOn(lensCorrection: true, lensWord: "auto"))
            layer.spots = [RepairSpot(id: id(902), centre: MaskPoint(0.25, 0.5), radius: 0.0125, shift: RepairShift(0.02, -0.01), found: true),
                           RepairSpot(id: id(903), centre: MaskPoint(0.75, 0.125), radius: 0.008)]
            layer.lines = [RepairLine(id: id(904), points: [MaskPoint(0.1, 0.1), MaskPoint(0.2, 0.15), MaskPoint(0.3, 0.12)],
                                      radius: 0.004, shift: RepairShift(0, 0.01))]
            layer.dust = RepairFind(sensitivity: 60, found: 1, capped: false, finder: 1)
            layer.scratches = RepairFind(sensitivity: 45, found: 0, capped: true, finder: 2)
            e.repairs = [layer]
        }
        return e
    }

    static func frame(_ n: Int, name: String, edit: FrameEdit, raw: Bool) -> LibraryFrame {
        var f = LibraryFrame(id: id(n), fileName: name, captureDate: date, camera: "Hasselblad X2D 100C", exposure: "1/250 s · f/5.6 · ISO 100",
                             originalSize: PixelSize(width: 11656, height: 8742), previewSize: PixelSize(width: 2048, height: 1536),
                             isRAW: raw, source: .linkedFolder(disk: "Fixture", path: "/Volumes/Fixture/2026/" + name),
                             original: .available, assetIdentifier: nil,
                             picture: .file(URL(fileURLWithPath: "/Volumes/Fixture/2026/" + name)), originalPicture: nil,
                             developed: DevelopedPicture(picture: .file(ImportService.root.appendingPathComponent("Previews/dev-\(n).heic")),
                                                         size: PixelSize(width: 2048, height: 1536), stamp: "stamp-\(n)"),
                             develop: .developed, isFavourite: false, edit: edit, importedAt: date, pair: nil, double: nil,
                             shotHere: nil, cameraCropRead: true)
        f.cameraCropReadVersion = 2
        return f
    }

    static func write(_ data: Data, _ name: String, in folder: URL) throws {
        try data.write(to: folder.appendingPathComponent(name), options: .atomic)
        print("wrote \(name) (\(data.count) bytes)")
    }

    static func main() throws {
        guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--write" else {
            print("usage: writer --write <empty folder>"); exit(2)
        }
        let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // library.json: `LibraryPersistence.write`'s encoder over `StoredLibrary`, the repairs split off first as
        // `LibraryPersistence.stored` splits them (`RepairShelf`), so the file holds what 2.5.0's holds.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let photo = frame(1, name: "B0001234.3FR", edit: edit(repairs: true), raw: true)
        var pair = HalfFramePair(folder: "Fixture")
        var left = HalfFramePair.Hole(path: "L.3FR", frame: id(1)), right = HalfFramePair.Hole(path: "R.3FR", frame: id(4))
        left.decode = photo.edit.decode
        right.decode.lensChromaticAberration = false
        pair.left = left; pair.right = right
        var paired = frame(2, name: "Half-Frame Pair 1", edit: edit(repairs: false), raw: false)
        paired.pair = pair
        var plain = frame(3, name: "DSC_0001.NEF", edit: FrameEdit(), raw: true)
        plain.cameraCropReadVersion = nil         // a frame 2.5.0 writes as 2.4.2 would: nothing new in it
        var variant = frame(5, name: "B0001234.3FR", edit: edit(repairs: false), raw: true)
        variant.variant = "8E1D4C2A-0000-4000-8000-000000000005"
        let (split, _, _) = RepairShelf.split([photo, paired, plain].map(StoredFrame.init), unread: [:], id: \.id, edit: \.edit)
        try write(try encoder.encode(StoredLibrary(frames: split, selectedID: id(1), folders: [])), "library.json", in: folder)
        // variants.json: the same coder, in the shelf's shape (`LibraryShelf`).
        try write(try encoder.encode(StoredDoubles(frames: [ShelfItem.read(StoredFrame(variant))])), "variants.json", in: folder)

        // An edit written whole, as a history step, a clip and a preset carry it: every 2.5.0 field, the repairs too.
        let sorted = JSONEncoder()
        sorted.outputFormatting = [.sortedKeys]
        try write(try sorted.encode(edit(repairs: true)), "frame-edit.json", in: folder)
        // A pair's recipe (`Pairs/<name>.spektrapair`, and `library.json`'s `frames[].pair`).
        try write(try sorted.encode(pair), "pair.spektrapair", in: folder)

        // look-presets.json, by the store: a preset of every group 2.5.0 lets a preset hold (`SettingsClip.transferable`).
        let presets = folder.appendingPathComponent("look-presets.json")
        try? FileManager.default.removeItem(at: presets)
        let clip = SettingsClip(groups: Set(ClipboardGroup.allCases), settings: edit(repairs: true), sourceName: "B0001234.3FR")
        guard PresetStore(url: presets).save(name: "Fixture 2.5.0", clip: clip) else { throw CocoaError(.fileWriteUnknown) }
        print("wrote look-presets.json")

        // export-recipes.json, by the store: the built-ins and a print-size recipe with its ppi and its resolution tag.
        let recipes = folder.appendingPathComponent("export-recipes.json")
        try? FileManager.default.removeItem(at: recipes)
        var printRecipe = ExportRecipe()
        printRecipe.size = .print(PrintSize(widthMM: 254, heightMM: 203.2, unit: .inch))
        printRecipe.ppi = 360
        printRecipe.tagsResolution = true
        printRecipe.format = .tiff
        let recipeStore = ExportRecipeStore(url: recipes)
        _ = recipeStore.add(printRecipe, named: "Print 10 x 8")
        print("wrote export-recipes.json")

        // The defaults 2.5.0 writes that 2.4.2 reads and writes back: Copy Settings' kept groups (`remember`) and the
        // recipe Export opens with (`AppSettings.save`: `JSONEncoder().encode(recipe)`).
        let suite = "spektralab.writer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        ClipboardGroup.remember([.filmAndPaper, .light, .lut, .repair, .lensCorrection], in: defaults)
        let groups = defaults.stringArray(forKey: ClipboardGroup.rememberedKey) ?? []
        defaults.removePersistentDomain(forName: suite)
        try write(try sorted.encode(groups), "clipboard-groups.json", in: folder)
        try write(try JSONEncoder().encode(printRecipe), "settings-recipe.json", in: folder)
    }
}
