//  AgentTools.swift — the one table of what an agent can ask SpektraLab for (ARCHITECTURE.md §7.16).
//
//  The command line (`SpektraLab cli <tool> '{…}'`) and the MCP server (`SpektraLab mcp`) are two
//  spellings of these calls, and both are only clients: each call goes over the app's socket and runs
//  in the running app, on its main actor, against its own library (`AgentServer`, `AgentExecutor`).
//  A catalog's database is held by the app's own `spklib-host`, so no second process may open one.
//
//  The table is the contract: a name, a one-line summary an agent reads to choose, and a JSON Schema
//  for the arguments. `validate` holds a call to its schema *whole* — an unknown key, a missing one, a
//  wrong type or a value out of range — before anything is opened, so a typo costs a refusal and not
//  half a change. It runs twice: in the client (a malformed call never launches the app) and in the app
//  (the socket is a door of its own). The executor's checks that need the library (does this picture
//  exist, can this film be printed on that paper) come after it and also before anything changes.
//
//  Foundation only: the client modes run before UIKit is touched, and `tools/agent_selftest.swift`
//  compiles this file alone.

import Foundation

/// Why a call did not do what it asked. `refused` is the caller's to fix (access off, an argument out of
/// range, a read-only source) and exits 2; `failed` is ours (the app could not be reached, an export
/// went wrong) and exits 1 — 1.x's split, kept.
enum AgentError: Error, CustomStringConvertible, Equatable {
    case refused(String)
    case failed(String)

    var description: String {
        switch self {
        case .refused(let s), .failed(let s): s
        }
    }
    var isRefusal: Bool { if case .refused = self { true } else { false } }
    var exitCode: Int32 { isRefusal ? 2 : 1 }
}

struct AgentTool {
    let name: String
    let summary: String
    /// JSON Schema properties, and which are required.
    let properties: [String: JSONValue]
    let required: [String]
    /// It changes a frame's edit or makes files from frames: refused while an export batch runs (trap 34's
    /// rule, `MacExportRun.isRunning`), as the window's own Develop is.
    var touchesFrames = false

    var inputSchema: JSONValue {
        ["type": "object", "properties": .object(properties),
         "required": .array(required.map(JSONValue.string)), "additionalProperties": false]
    }
}

enum AgentTools {
    // MARK: the shared argument shapes

    private static let imageID: JSONValue = [
        "type": "string",
        "description": "A picture's id as list_images gives it, \"<source id>/<image id>\"; a bare image id means the selected source.",
    ]
    private static let images: JSONValue = ["type": "array", "items": imageID, "minItems": 1, "maxItems": 500,
                                            "description": "Picture ids from list_images (1 to 500)."]
    private static let sourceID: JSONValue = ["type": "string", "description": "A source id from list_sources; the selected source when left out."]
    static let colourNames = ["none", "red", "orange", "yellow", "green", "blue", "pink", "purple"]
    static let autoExposureMethods = ["balanced", "center", "protect_highlights", "protect_shadows"]
    static let filmSides = ["short", "long"]
    static let cropAspects = ["free", "original", "originalPortrait", "square",
                              "r3x2", "r2x3", "r4x3", "r3x4", "r16x9", "r9x16",
                              "r5x4", "r4x5", "r7x5", "r5x7"]
    static let curveChannels = ["rgb", "luma", "red", "green", "blue"]
    static let whiteBalanceModes = ["As Shot", "Daylight", "Cloudy", "Shade", "Tungsten", "Fluorescent", "Custom"]
    static let colorBalanceZones = ["master", "shadows", "midtones", "highlights"]
    static let hslHues = ["red", "orange", "yellow", "green", "aqua", "blue", "purple", "magenta"]
    static let mixerChannels = ["red", "green", "blue"]

    private static func objectSchema(_ props: [String: JSONValue], required: [String] = []) -> JSONValue {
        var s: [String: JSONValue] = [
            "type": "object",
            "properties": .object(props),
            "additionalProperties": false,
        ]
        if !required.isEmpty { s["required"] = .array(required.map(JSONValue.string)) }
        return .object(s)
    }

    private static let curvePointSchema: JSONValue = objectSchema([
        "x": ["type": "number", "minimum": 0, "maximum": 1],
        "y": ["type": "number", "minimum": 0, "maximum": 1],
    ], required: ["x", "y"])

    private static let parametricCurveSchema: JSONValue = objectSchema([
        "highlights": ["type": "number", "minimum": -100, "maximum": 100],
        "lights": ["type": "number", "minimum": -100, "maximum": 100],
        "darks": ["type": "number", "minimum": -100, "maximum": 100],
        "shadows": ["type": "number", "minimum": -100, "maximum": 100],
        "shadow_split": ["type": "number", "minimum": 0.05, "maximum": 0.95],
        "midtone_split": ["type": "number", "minimum": 0.05, "maximum": 0.95],
        "highlight_split": ["type": "number", "minimum": 0.05, "maximum": 0.95],
    ])

    private static let curveChannelSchema: JSONValue = objectSchema([
        "points": ["type": "array", "items": curvePointSchema, "minItems": 2, "maxItems": 32,
                   "description": "Control points in [0, 1] x [0, 1], distinct x values."],
        "parametric": parametricCurveSchema,
    ])
    private static let curvesSchema: JSONValue = objectSchema(Dictionary(uniqueKeysWithValues: curveChannels.map { ($0, curveChannelSchema) }))

    private static let colorZoneSchema: JSONValue = objectSchema([
        "hue": ["type": "number", "minimum": -360, "maximum": 360, "description": "Hue angle in degrees (0=red, 120=green, 240=blue)."],
        "saturation": ["type": "number", "minimum": 0, "maximum": 1, "description": "Wheel radius (0 to 1)."],
        "luminance": ["type": "number", "minimum": -1, "maximum": 1, "description": "Zone luminance (-1 to 1)."],
    ])

    private static let hslBandSchema: JSONValue = objectSchema([
        "hue": ["type": "number", "minimum": -100, "maximum": 100],
        "saturation": ["type": "number", "minimum": -100, "maximum": 100],
        "luminance": ["type": "number", "minimum": -100, "maximum": 100],
    ])

    private static let mixerRowSchema: JSONValue = objectSchema([
        "red": ["type": "number", "minimum": -100, "maximum": 100],
        "green": ["type": "number", "minimum": -100, "maximum": 100],
        "blue": ["type": "number", "minimum": -100, "maximum": 100],
    ])

    private static let lutArgSchema: JSONValue = [
        "type": ["object", "null"],
        "properties": .object([
            "id": ["type": "string", "minLength": 1, "description": "A LUT id from list_luts."],
            "on": ["type": "boolean"],
            "intensity": ["type": "number", "minimum": 0, "maximum": 100],
        ]),
        "additionalProperties": false,
        "required": ["id"],
        "description": "A managed 3D LUT from list_luts, or null to clear.",
    ]

    private static let cropRectSchema: JSONValue = objectSchema([
        "x": ["type": "number", "minimum": 0, "maximum": 1],
        "y": ["type": "number", "minimum": 0, "maximum": 1],
        "width": ["type": "number", "minimum": 0.01, "maximum": 1],
        "height": ["type": "number", "minimum": 0.01, "maximum": 1],
    ], required: ["x", "y", "width", "height"])

    static let all: [AgentTool] = [
        .init(name: "list_sources",
              summary: "The library's sources (SpektraLab catalogs and sessions, Capture One catalogs and sessions, linked folders): id, name, kind, status, image count, whether read-only, which one is selected.",
              properties: [:], required: []),
        .init(name: "open_source",
              summary: "Select a source in the window, by id, or open one from disk by path: a .spkcatalog, a SpektraLab session folder, a .cocatalog, a Capture One session or any folder (linked where it is; nothing is copied).",
              properties: ["id": ["type": "string", "description": "A source id from list_sources."],
                           "path": ["type": "string", "description": "An absolute path to a catalog, a session or a folder."]],
              required: []),
        .init(name: "create_catalog",
              summary: "Make a new SpektraLab catalog, <folder>/<name>.spkcatalog, and select it. Imports into it are referenced where the files are, unless copied.",
              properties: ["name": ["type": "string", "minLength": 1, "description": "The catalog's name."],
                           "folder": ["type": "string", "description": "An absolute path to the folder it is made in."]],
              required: ["name", "folder"]),
        .init(name: "create_session",
              summary: "Make a new SpektraLab session (a folder with Capture, Selects, Output and Trash) in a folder, and select it. Imports into it are copied into Capture, unless referenced.",
              properties: ["name": ["type": "string", "minLength": 1, "description": "The session's name."],
                           "folder": ["type": "string", "description": "An absolute path to the folder it is made in."]],
              required: ["name", "folder"]),
        .init(name: "list_collections",
              summary: "A source's collections, flattened in the window's order (All Images, Recent Imports, Trash, albums, projects, folders) with their depth. Selects that source in the window.",
              properties: ["source": sourceID], required: []),
        .init(name: "list_images",
              summary: "Pictures of a collection (All Images when none is named), filtered and paged: id, file name, path, kind, rating, colour label, capture time, trashed, offline, and the film, paper and develop state SpektraLab has for it. Selects that source, collection and filter in the window; filters not given are cleared.",
              properties: ["source": sourceID,
                           "collection": ["type": "string", "description": "A collection id from list_collections."],
                           "text": ["type": "string", "description": "File name contains."],
                           "min_rating": ["type": "integer", "minimum": 0, "maximum": 5, "description": "At least this many stars."],
                           "color_labels": ["type": "array", "items": ["type": "string", "enum": .array(colourNames.map(JSONValue.string))],
                                            "description": "Any of these colour labels (\"none\" is no label)."],
                           "offset": ["type": "integer", "minimum": 0, "description": "Rows to skip (default 0)."],
                           "limit": ["type": "integer", "minimum": 1, "maximum": 500, "description": "Rows to return (default 100, at most 500)."]],
              required: []),
        .init(name: "import_images",
              summary: "Import files into a SpektraLab catalog or session (a folder's own files, one level, for a folder path). mode \"reference\" leaves them where they are, \"copy\" copies them in; the source's default when left out (a catalog references, a session copies). Returns how many were added.",
              properties: ["paths": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 2000,
                                     "description": "Absolute paths of picture files or folders."],
                           "source": sourceID,
                           "mode": ["type": "string", "enum": ["copy", "reference"], "description": "Copy in, or reference where they are."]],
              required: ["paths"]),
        .init(name: "trash_images",
              summary: "Move pictures to their source's Trash collection (SpektraLab catalogs, sessions and folders; Capture One's are read-only). No file is moved or deleted; restore_images puts them back.",
              properties: ["images": images], required: ["images"]),
        .init(name: "restore_images",
              summary: "Take pictures out of their source's Trash collection, back where they were.",
              properties: ["images": images], required: ["images"]),
        .init(name: "set_rating",
              summary: "Set the star rating, 0 to 5. null hands a Capture One picture back to Capture One's own rating.",
              properties: ["images": images,
                           "rating": ["type": ["integer", "null"], "minimum": 0, "maximum": 5, "description": "0 to 5 stars, or null."]],
              required: ["images", "rating"]),
        .init(name: "set_color_label",
              summary: "Set the colour label. \"none\" is no label; null hands a Capture One picture back to Capture One's own label.",
              properties: ["images": images,
                           "color": ["type": ["string", "null"], "enum": .array(colourNames.map(JSONValue.string) + [.null]),
                                     "description": "none, red, orange, yellow, green, blue, pink or purple; or null."]],
              required: ["images", "color"]),
        .init(name: "list_recipes",
              summary: "The export recipes, by name, in the order Export lists them; the first is export_images' default.",
              properties: [:], required: []),
        .init(name: "export_images",
              summary: "Export pictures as developed in SpektraLab, each rendered again from its original with a saved recipe (the first when none is named), into a folder (made when missing; a name already there gets -2). Waits until the batch ends and reports each picture's file or problem.",
              properties: ["images": images,
                           "recipe": ["type": "string", "description": "A recipe name from list_recipes."],
                           "folder": ["type": "string", "description": "An absolute path of the folder the files go into."]],
              required: ["images", "folder"], touchesFrames: true),
        .init(name: "list_stocks",
              summary: "The films and papers by id (kind, positive, monochrome), and the Digital Intermediate. A slide (positive) film is scanned, never printed; a black-and-white film prints only on a black-and-white paper, a colour film only on a colour one.",
              properties: [:], required: []),
        .init(name: "list_luts",
              summary: "The managed 3D LUTs imported into SpektraLab: id, name, size, encoding, and whether the table file is present.",
              properties: [:], required: []),
        .init(name: "get_develop",
              summary: "A picture's full develop and edit settings in SpektraLab: film, paper, Digital Intermediate, Film Exposure, decode settings (WB, lens correction, scene curve), darkroom effects/enlarger/HDR/EDR, Layer 2 adjustments (light, vignette, curves, WB, saturation, vibrance, color balance, HSL, channel mixer, LUT), develop geometry, print crop, and develop state. A picture never opened in SpektraLab says what a new frame would start with.",
              properties: ["image": imageID], required: ["image"]),
        .init(name: "set_decode",
              summary: "Change a picture's pre-film decode settings (re-decodes/re-develops): white balance (preset, Kelvin temperature, tint, tint_as_shot) and lens correction, both for RAW pictures only, and scene_curve, for any picture (5-channel point and parametric curves on the scene before the film: 0 to 1 on both axes is -8 to +8 stops about the metered mid-grey, so 0.5 is mid-grey). Makes the picture's SpektraLab frame if it has none.",
              properties: ["image": imageID,
                           "reset": ["type": "boolean", "description": "true: reset white balance to As Shot and clear scene_curve before applying other fields (leaves lens correction intact)."],
                           "white_balance": ["type": "string", "enum": .array(whiteBalanceModes.map(JSONValue.string)),
                                             "description": "White balance mode (As Shot, Daylight, Cloudy, Shade, Tungsten, Fluorescent, Custom)."],
                           "temperature": ["type": "number", "minimum": 2000, "maximum": 10000,
                                           "description": "Custom decode temperature in Kelvin (2000 to 10000); switches temperature mode to Custom."],
                           "tint": ["type": "number", "minimum": -150, "maximum": 150,
                                    "description": "Custom decode tint (-150 to 150); switches tint mode off As Shot."],
                           "tint_as_shot": ["type": "boolean", "description": "true: use camera's As Shot tint; false: use custom tint."],
                           "lens_correction": ["type": "boolean", "description": "Enable lens correction at decode."],
                           "lens_distortion": ["type": "number", "minimum": 0, "maximum": 100],
                           "lens_light_falloff": ["type": "number", "minimum": 0, "maximum": 100],
                           "lens_hide_distorted_areas": ["type": "boolean"],
                           "lens_chromatic_aberration": ["type": "boolean"],
                           "scene_curve": curvesSchema],
              required: ["image"], touchesFrames: true),
        .init(name: "set_develop",
              summary: "Change a picture's Layer 1 film/darkroom settings: film, paper, Digital Intermediate, Film Exposure, applies_film, auto exposure, format size, grain/halation/scatter/couplers/glare, enlarger brightness/Y/M filter shifts/pre-flash, print_effects, EDR, HDR and HDR peak. Makes the picture's SpektraLab frame if it has none; the original file is never written.",
              properties: ["image": imageID,
                           "film": ["type": "string", "description": "A film id from list_stocks."],
                           "paper": ["type": "string", "description": "A paper id from list_stocks."],
                           "digital_intermediate": ["type": "boolean", "description": "true: scan the negative as a Digital Intermediate instead of printing it (colour negatives only); false: print it on its paper."],
                           "film_exposure_ev": ["type": "number", "minimum": -8, "maximum": 8, "description": "Film Exposure, stops (-8 to 8)."],
                           "applies_film": ["type": "boolean", "description": "Develop's Apply Film Emulation switch. false: the picture without the film's colour, blur and grain; the film settings are kept for when it is on again. Refused as false on a double exposure, which is always developed through its film."],
                           "auto_exposure": ["type": "boolean", "description": "true: enable engine auto-exposure meter; false: use source exposure plus film_exposure_ev."],
                           "auto_exposure_method": ["type": "string", "enum": .array(autoExposureMethods.map(JSONValue.string)),
                                                    "description": "Metering intent: balanced, center, protect_highlights or protect_shadows."],
                           "film_frame": ["type": "string", "minLength": 1, "description": "Frame size preset (e.g. 8mm, 110, APS, 135, 120, 65mm 120, 4x5, 5x7, 8x10, Custom)."],
                           "film_side": ["type": "string", "enum": .array(filmSides.map(JSONValue.string)), "description": "Which side to measure: short or long. Without film_frame or side_length_mm, requires an existing Custom frame."],
                           "side_length_mm": ["type": "number", "minimum": 3, "maximum": 300, "description": "Custom side length in mm (3 to 300)."],
                           "grain_active": ["type": "boolean"],
                           "grain_amount": ["type": "number", "minimum": 0, "maximum": 2, "description": "Grain multiplier (0 to 2; 1 is stock default)."],
                           "grain_softness_um": ["type": "number", "minimum": 0, "maximum": 16, "description": "Grain softness blur in micrometres (0 to 16)."],
                           "grain_layered": ["type": "boolean", "description": "true: three-sublayer colour grain; false: single-layer."],
                           "halation_active": ["type": "boolean"],
                           "halation_amount": ["type": "number", "minimum": 0, "maximum": 4, "description": "Halation area multiplier (0 to 4)."],
                           "scatter_amount": ["type": "number", "minimum": 0, "maximum": 1, "description": "In-emulsion scatter weight (0 to 1)."],
                           "antihalation_removed": ["type": "boolean", "description": "Remove film anti-halation backing layer."],
                           "couplers_active": ["type": "boolean"],
                           "couplers_amount": ["type": "number", "minimum": 0, "maximum": 1.5, "description": "DIR couplers amount (0 to 1.5)."],
                           "glare_active": ["type": "boolean"],
                           "glare_amount": ["type": "number", "minimum": 0, "maximum": 30, "description": "Print glare area multiplier (0 to 30)."],
                           "print_brightness_stops": ["type": "number", "minimum": -3, "maximum": 3, "description": "Enlarger brightness in stops (-3 to 3, brighter positive)."],
                           "y_filter_shift": ["type": "number", "minimum": -1, "maximum": 1, "description": "Yellow-blue enlarger filter shift (-1 to 1)."],
                           "m_filter_shift": ["type": "number", "minimum": -1, "maximum": 1, "description": "Magenta-green enlarger filter shift (-1 to 1)."],
                           "preflash_exposure": ["type": "number", "minimum": 0, "maximum": 0.2, "description": "Enlarger pre-flash exposure (0 to 0.2; the app's Pre-flash slider shows 0.2 as 1.00)."],
                           "print_effects": ["type": "boolean", "description": "false: bypass glare and pre-flash without clearing their values."],
                           "edr": ["type": "boolean", "description": "Extended Dynamic Range (prints only). HDR stands down while it is on."],
                           "hdr": ["type": "boolean", "description": "Enable HDR on this picture: exports carry a gain map. render_preview stays SDR."],
                           "hdr_peak_stops": ["type": "number", "minimum": 0.5, "maximum": 4, "description": "HDR peak brightness over SDR white in stops (0.5 to 4)."]],
              required: ["image"], touchesFrames: true),
        .init(name: "set_edit",
              summary: "Change a picture's Layer 2 post-print adjustments (real-time GPU pass, does not re-develop film): white balance, tone, vignette, curves (point and parametric), saturation, vibrance, color balance wheels, 8-band HSL, channel mixer, and managed 3D LUT. Makes the picture's SpektraLab frame if it has none.",
              properties: ["image": imageID,
                           "reset": ["type": "boolean", "description": "true: reset all Layer 2 adjustments to neutral before applying other fields."],
                           "enabled": ["type": "boolean", "description": "Master switch for Layer 2 adjustments."],
                           "temperature": ["type": "number", "minimum": -100, "maximum": 100, "description": "Blue to amber offset (-100 to 100)."],
                           "tint": ["type": "number", "minimum": -100, "maximum": 100, "description": "Green to magenta offset (-100 to 100)."],
                           "exposure": ["type": "number", "minimum": -3, "maximum": 3, "description": "Exposure offset in stops (-3 to 3)."],
                           "contrast": ["type": "number", "minimum": -50, "maximum": 50],
                           "brightness": ["type": "number", "minimum": -50, "maximum": 50],
                           "highlights": ["type": "number", "minimum": -100, "maximum": 100],
                           "shadows": ["type": "number", "minimum": -100, "maximum": 100],
                           "whites": ["type": "number", "minimum": -50, "maximum": 50],
                           "blacks": ["type": "number", "minimum": -50, "maximum": 50, "description": "Lightroom-style Blacks (-50 crushes, +50 lifts)."],
                           "saturation": ["type": "number", "minimum": -100, "maximum": 100],
                           "vibrance": ["type": "number", "minimum": -100, "maximum": 100],
                           "vignette": objectSchema([
                               "amount": ["type": "number", "minimum": -100, "maximum": 100, "description": "Negative darkens corners."],
                               "midpoint": ["type": "number", "minimum": 0, "maximum": 100],
                           ]),
                           "curves": curvesSchema,
                           "color_balance": objectSchema(Dictionary(uniqueKeysWithValues: colorBalanceZones.map { ($0, colorZoneSchema) })),
                           "hsl": objectSchema(Dictionary(uniqueKeysWithValues: hslHues.map { ($0, hslBandSchema) })),
                           "channel_mixer": objectSchema(Dictionary(uniqueKeysWithValues: mixerChannels.map { ($0, mixerRowSchema) })),
                           "lut": lutArgSchema],
              required: ["image"], touchesFrames: true),
        .init(name: "set_geometry",
              summary: "Change crop, aspect ratio, straighten, turns, flips, or RAW perspective. The default print target crops the finished picture, film edge included; develop crops the source or positions it in an active film gate. crop and aspect are in the picture's own axes, before quarter_turns and flips: with 1 or 3 quarter turns, r3x2 is seen as 2:3. quarter_turns, angle and flips are absolute, not added to what is there.",
              properties: ["image": imageID,
                           "target": ["type": "string", "enum": ["print", "develop"], "description": "print (default, post-film) or develop (pre-film; perspective on RAW only)."],
                           "reset": ["type": "boolean", "description": "true: reset the target geometry to identity before applying other fields."],
                           "crop": cropRectSchema,
                           "aspect": ["type": "string", "enum": .array(cropAspects.map(JSONValue.string)),
                                      "description": "Constrains the crop, including a supplied rectangle, which keeps its centre and about its area. It stays in force for later crops until changed; free takes a rectangle as given. Unavailable on develop when the film gate fixes the aspect."],
                           "angle": ["type": "number", "minimum": -45, "maximum": 45, "description": "Fine straighten in degrees; positive turns the picture counter-clockwise (clockwise when it is flipped one way)."],
                           "quarter_turns": ["type": "integer", "minimum": 0, "maximum": 3, "description": "90-degree clockwise rotations (0 to 3)."],
                           "flip_h": ["type": "boolean"],
                           "flip_v": ["type": "boolean"],
                           "vertical": ["type": "number", "minimum": -30, "maximum": 30, "description": "Vertical perspective in degrees (RAW develop only)."],
                           "horizontal": ["type": "number", "minimum": -30, "maximum": 30, "description": "Horizontal perspective in degrees (RAW develop only)."]],
              required: ["image"], touchesFrames: true),
        .init(name: "render_preview",
              summary: "Render the current edit as a downscaled sRGB JPEG preview without saving a file: the SDR picture an export would make, crops, film edge and layers included, without the original's camera metadata. Makes the picture's SpektraLab frame if it has none. Returns an MCP image block and its dimensions by default.",
              properties: ["image": imageID,
                           "max_edge": ["type": "integer", "minimum": 256, "maximum": 2048, "description": "Long edge in pixels (default 1024)."],
                           "quality": ["type": "integer", "minimum": 40, "maximum": 100, "description": "JPEG quality (default 82)."],
                           "include_base64": ["type": "boolean", "description": "Include the JPEG (default true; an MCP image block). False returns only dimensions and byte count."]],
              required: ["image"], touchesFrames: true),
    ]

    static func named(_ name: String) -> AgentTool? { all.first { $0.name == name } }

    // MARK: validating a call

    /// The call held to its tool's schema, whole: the arguments as an object, or the refusal that names
    /// the first thing wrong. Nothing is looked up; that is the executor's, after this.
    static func validate(_ name: String, _ arguments: JSONValue?) throws -> [String: JSONValue] {
        guard let tool = named(name) else {
            throw AgentError.refused("No tool named \(name). `SpektraLab cli tools` lists them.")
        }
        let args: [String: JSONValue]
        switch arguments {
        case nil, .null?: args = [:]
        case .object(let o)?: args = o
        default: throw AgentError.refused("\(name)'s arguments must be a JSON object.")
        }
        if let extra = args.keys.sorted().first(where: { tool.properties[$0] == nil }) {
            throw AgentError.refused("\(name) takes no argument \(extra).")
        }
        if let missing = tool.required.first(where: { args[$0] == nil }) {
            throw AgentError.refused("\(name) needs \(missing).")
        }
        for key in args.keys.sorted() {
            if let problem = check(args[key]!, against: tool.properties[key]!) {
                throw AgentError.refused("\(name): \(key) \(problem).")
            }
        }
        return args
    }

    /// What is wrong with `value` under `schema` (the subset the table uses: type, a list of types, enum,
    /// minimum/maximum, minLength, items, minItems/maxItems, and nested object properties/required/
    /// additionalProperties), or nil.
    static func check(_ value: JSONValue, against schema: JSONValue) -> String? {
        let types: [String]
        switch schema["type"] {
        case .string(let t)?: types = [t]
        case .array(let ts)?: types = ts.compactMap(\.string)
        default: types = []
        }
        if !types.isEmpty, !types.contains(where: { matches(value, $0) }) {
            let words = ["string": "a string", "integer": "an integer", "number": "a number", "boolean": "true or false",
                         "array": "a list", "object": "an object", "null": "null"]
            return "must be " + types.map { words[$0] ?? $0 }.joined(separator: " or ")
        }
        if case .array(let allowed)? = schema["enum"], !allowed.contains(value) {
            return "must be one of " + allowed.map { $0 == .null ? "null" : $0.text() }.joined(separator: ", ")
        }
        if let d = value.number {
            if let lo = schema["minimum"]?.number, d < lo { return "must be at least \(format(lo))" }
            if let hi = schema["maximum"]?.number, d > hi { return "must be at most \(format(hi))" }
        }
        if let s = value.string, let least = schema["minLength"]?.number, s.trimmingCharacters(in: .whitespacesAndNewlines).count < Int(least) {
            return "must not be empty"
        }
        if case .array(let items) = value {
            if let least = schema["minItems"]?.number, items.count < Int(least) { return "needs at least \(Int(least)) item\(least == 1 ? "" : "s")" }
            if let most = schema["maxItems"]?.number, items.count > Int(most) { return "takes at most \(Int(most)) items" }
            if let item = schema["items"] {
                for (i, v) in items.enumerated() {
                    if let problem = check(v, against: item) { return "[\(i)] \(problem)" }
                }
            }
        }
        if case .object(let obj) = value, case .object(let props)? = schema["properties"] {
            if schema["additionalProperties"] == .bool(false),
               let extra = obj.keys.sorted().first(where: { props[$0] == nil }) {
                return "takes no field \(extra)"
            }
            if case .array(let req)? = schema["required"] {
                for r in req.compactMap(\.string) where obj[r] == nil { return "needs \(r)" }
            }
            for key in obj.keys.sorted() {
                if let sub = props[key], let problem = check(obj[key]!, against: sub) { return ".\(key) \(problem)" }
            }
        }
        return nil
    }

    private static func matches(_ value: JSONValue, _ type: String) -> Bool {
        switch (type, value) {
        case ("null", .null), ("boolean", .bool), ("string", .string), ("array", .array), ("object", .object), ("number", .number): true
        // An integer is a number with nothing after the point (JSON has one number type).
        case ("integer", .number(let d)): d.rounded() == d && abs(d) < 1e15
        default: false
        }
    }

    private static func format(_ d: Double) -> String { d.rounded() == d ? String(Int(d)) : String(d) }

    /// The tools as `cli tools` prints them and MCP's `tools/list` sends them.
    static var listing: JSONValue {
        .array(all.map { t in ["name": .string(t.name), "description": .string(t.summary), "inputSchema": t.inputSchema] })
    }
}
