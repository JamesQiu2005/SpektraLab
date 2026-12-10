//  Format.swift — how the pages write numbers and dates.
//
//  One place, so "+0.3 EV" on the dial, in the status line and in Copy Settings
//  is the same string. The drawings' conventions: a true minus (−), a thin
//  multiplication sign in sizes (6,000 × 4,000), a middle dot between parts.

import Foundation

enum Fmt {
    /// The separator in a status line: "Developing  ·  Film Exp. +0.3". Wider than the
    /// single-spaced dot inside a value ("Porta 400 · Supera Enduro").
    static let dot = "  ·  "

    /// "+0.3", "−1.25", "0.00" at 0 when `plusAtZero` is false.
    static func signed(_ v: Double, decimals: Int = 1, plusAtZero: Bool = false) -> String {
        let body = String(format: "%.\(decimals)f", abs(v))
        let zero = Double(body) == 0
        if zero { return plusAtZero ? "±" + body : body }
        return (v < 0 ? "−" : "+") + body
    }

    /// "6,000".
    static func thousands(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    /// "12.0 MP".
    static func megapixels(_ mp: Double) -> String { String(format: "%.1f MP", mp) }

    /// "6.9 GB", "0.2 GB".
    static func gigabytes(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1_073_741_824) }

    /// "9.1 MB", "640 KB": an export's estimated size (decimal units, as Finder counts a file).
    static func fileSize(_ bytes: Int64) -> String {
        let b = Double(max(bytes, 0))
        if b >= 1e9 { return String(format: "%.1f GB", b / 1e9) }
        if b >= 1e6 { return String(format: b >= 1e8 ? "%.0f MB" : "%.1f MB", b / 1e6) }
        return String(format: "%.0f KB", max(b / 1e3, 1))
    }

    /// "1.00×".
    static func times(_ v: Double) -> String { String(format: "%.2f×", v) }

    /// English writes its dates as the drawings do ("28 Sep 2026"). Chinese writes them its own
    /// way round ("2026年9月28日"), which is `chinese`, in the script the app is in (`Language`);
    /// Japanese writes them the same way round, its weekday its own ("日曜日").
    private static func formatter(_ format: String, chinese: String) -> DateFormatter {
        let f = DateFormatter()
        let language = Language.shared.current
        f.locale = Locale(identifier: language.writesDatesWithYearFirst ? language.rawValue : "en_GB")
        f.dateFormat = language.writesDatesWithYearFirst ? chinese : format
        return f
    }
    private static func clock(_ d: Date) -> String { formatter("HH:mm", chinese: "HH:mm").string(from: d) }

    /// "28 Sep 2026 · 18:42": the library's line under the top frame.
    static func stamp(_ d: Date) -> String { formatter("d MMM yyyy", chinese: "y年M月d日").string(from: d) + " · " + clock(d) }

    /// "Sunday 28 Sep 2026 · 18:42": Info's first line.
    static func longStamp(_ d: Date) -> String { formatter("EEEE d MMM yyyy", chinese: "y年M月d日 EEEE").string(from: d) + " · " + clock(d) }

    /// "30 Sep": the date beside a day's name in the grid.
    static func dayMonth(_ d: Date) -> String { formatter("d MMM", chinese: "M月d日").string(from: d) }

    /// "Today", "Yesterday", else the weekday: the grid's group name.
    static func dayName(_ d: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(d, inSameDayAs: now) { return L("Today") }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: y) { return L("Yesterday") }
        return formatter("EEEE", chinese: "EEEE").string(from: d)
    }
}

/// A picture's size in pixels.
struct PixelSize: Codable, Equatable, Hashable, Sendable {
    /// The keys as they are written: renaming a property must not move its key.
    enum CodingKeys: String, CodingKey { case width = "width", height = "height" }
    var width: Int
    var height: Int

    var megapixels: Double { Double(width) * Double(height) / 1_000_000 }
    var aspect: Double { height > 0 ? Double(width) / Double(height) : 1 }
    var longEdge: Int { max(width, height) }
    var shortEdge: Int { min(width, height) }
    /// "6,000 × 4,000".
    var text: String { "\(Fmt.thousands(width)) × \(Fmt.thousands(height))" }

    /// The same shape with `megapixels` pixels (never larger than this).
    func scaled(toMegapixels mp: Double) -> PixelSize {
        guard megapixels > mp, mp > 0 else { return self }
        let s = (mp / megapixels).squareRoot()
        return PixelSize(width: Int((Double(width) * s).rounded()), height: Int((Double(height) * s).rounded()))
    }

    /// The same shape with this short edge (never larger than this).
    func scaled(toShortEdge edge: Int) -> PixelSize {
        guard shortEdge > edge, edge > 0 else { return self }
        let s = Double(edge) / Double(shortEdge)
        return PixelSize(width: Int((Double(width) * s).rounded()), height: Int((Double(height) * s).rounded()))
    }

    /// The same shape with this long edge (never larger than this).
    func scaled(toLongEdge edge: Int) -> PixelSize {
        guard longEdge > edge, edge > 0 else { return self }
        let s = Double(edge) / Double(longEdge)
        return PixelSize(width: Int((Double(width) * s).rounded()), height: Int((Double(height) * s).rounded()))
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}

// MARK: - what a later SpektraLab wrote, kept

/// **The keys a later SpektraLab wrote that this build does not know** (2.4.3). Until 2.4.3 every edit was re-encoded
/// through this build's coders, which write only the keys they know, so a library a 2.5.0 build wrote lost its LUT
/// reference, its Grain Softness, its 色差 switch, its repair layers (in a history step or a preset) and a frame's crop
/// reader's version at this build's next save. Read where a level that a later build extends is decoded — the edit
/// (`FrameEdit`), its decode (`DecodeSettings`), its effects (`EffectStrengths`), its Layer 2 (`Adjustments`) and a
/// frame of the library (`StoredFrame`) — and written back where it is encoded, as it was read.
/// `tools/keeps_2_5_0_check.swift` holds it against files 2.5.0's own types wrote (`tools/persisted_2.5.0`).
///
/// - **Never applied**, and never part of `==` or a hash: two values that differ only in what this build cannot read
///   are the same value to it, so nothing is developed, cached or saved again for it.
/// - **Left out of a cache's key** (`omitted`, set in the encoder's `userInfo`: `Adjustments.key`): a name on disk made
///   from an encoding must be this build's own, or an edited copy made without a later build's LUT would take the name
///   that build gives the copy with it.
/// - A whole value replaced (a reset, a paste of the whole group) takes what it is replaced with, kept keys and all.
///
/// Here because every compile of the model reads this file: the self-tests' lists name it beside `FilmParams.swift`,
/// `Adjustments.swift` and `FrameEdit.swift`.
struct KeptKeys: Equatable, Hashable, Sendable {
    /// The keys as read, and their values.
    private(set) var values: [String: KeptJSON] = [:]
    var isEmpty: Bool { values.isEmpty }

    init() {}

    /// Every key of the object `decoder` holds that `Known` does not name. Nothing where it holds no object.
    init<Known: CodingKey & CaseIterable>(from decoder: Decoder, besides _: Known.Type) {
        guard let c = try? decoder.container(keyedBy: KeptJSON.Key.self) else { return }
        let known = Set(Known.allCases.map(\.stringValue))
        for key in c.allKeys where !known.contains(key.stringValue) {
            if let value = try? c.decode(KeptJSON.self, forKey: key) { values[key.stringValue] = value }
        }
    }

    /// Writes the kept keys into the object `encoder` is writing, beside the ones the type writes itself.
    func encode(to encoder: Encoder) throws {
        guard !values.isEmpty, encoder.userInfo[Self.omitted] as? Bool != true else { return }
        var c = encoder.container(keyedBy: KeptJSON.Key.self)
        for (key, value) in values { try c.encode(value, forKey: KeptJSON.Key(stringValue: key)) }
    }

    /// An encoding made for a key (a cache's, a file's name), not to be kept: the kept keys are left out of it.
    static let omitted = CodingUserInfoKey(rawValue: "spektralab.keptKeys.omitted")!

    static func == (_: KeptKeys, _: KeptKeys) -> Bool { true }
    func hash(into _: inout Hasher) {}
}

/// Any JSON, read and written back as it was (`KeptKeys`): a number is kept as an integer where it is one, so an id or
/// a count is written back as it was read (`ShelfJSON`'s rule, which the library's shelves keep for whole items).
indirect enum KeptJSON: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([KeptJSON])
    case object([String: KeptJSON])

    struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        if let object = try? decoder.container(keyedBy: Key.self) {
            var out: [String: KeptJSON] = [:]
            for key in object.allKeys { out[key.stringValue] = try object.decode(KeptJSON.self, forKey: key) }
            self = .object(out)
            return
        }
        if var list = try? decoder.unkeyedContainer() {
            var out: [KeptJSON] = []
            while !list.isAtEnd { out.append(try list.decode(KeptJSON.self)) }
            self = .array(out)
            return
        }
        let one = try decoder.singleValueContainer()
        if one.decodeNil() { self = .null }
        else if let b = try? one.decode(Bool.self) { self = .bool(b) }
        else if let i = try? one.decode(Int64.self) { self = .integer(i) }
        else if let d = try? one.decode(Double.self) { self = .number(d) }
        else { self = .string(try one.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .object(let o):
            var c = encoder.container(keyedBy: Key.self)
            for (k, v) in o { try c.encode(v, forKey: Key(stringValue: k)) }
        case .array(let a):
            var c = encoder.unkeyedContainer()
            for v in a { try c.encode(v) }
        case .null: var c = encoder.singleValueContainer(); try c.encodeNil()
        case .bool(let b): var c = encoder.singleValueContainer(); try c.encode(b)
        case .integer(let i): var c = encoder.singleValueContainer(); try c.encode(i)
        case .number(let d): var c = encoder.singleValueContainer(); try c.encode(d)
        case .string(let s): var c = encoder.singleValueContainer(); try c.encode(s)
        }
    }
}
