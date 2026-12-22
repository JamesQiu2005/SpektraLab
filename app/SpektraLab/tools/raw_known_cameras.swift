// raw_known_cameras.swift — the camera and lens pairs the RAW checks' tighter bars were measured on, and who corrects the
// lens of each (Core Image, the file's own parameters read by the app, or nobody), from raw_samples_check's table.
//
// `curated_RAW_test/` takes anybody's files (2026-12-22). Whether a lens is corrected, and by whom, depends on the body,
// the lens and Apple's tables, so for a pair that is not here the checks print what they read (`look:`) and hold only
// what is true of every RAW. Shared by raw_samples_check and lens_profile_selftest: one table, never two (trap 28).

import Foundation

enum RawFolder {
    static let extensions: Set<String> = ["arw", "nef", "cr2", "cr3", "raf", "rw2", "orf", "dng"]
    /// Every RAW under `root`, sorted. A folder whose name starts with "_" holds what was made from them and is left out;
    /// a file's own name may start so (a Nikon's `_DSC2663.NEF`).
    static func files(_ root: URL) -> [URL] {
        (FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? [])
            .filter { extensions.contains(($0 as NSString).pathExtension.lowercased())
                && !$0.split(separator: "/").dropLast().contains { $0.hasPrefix("_") } }
            .sorted().map { root.appendingPathComponent($0) }
    }
}

enum KnownCameras {
    enum Corrector: String { case coreImage = "core-image", embedded, nobody }

    /// "camera|lens", the lens as EXIF names it ("" where it names none).
    static let corrector: [String: Corrector] = [
        "ILCE-7M5|85mm F1.4 DG HSM | Art 018": .embedded,
        "ILCE-7M5|FE 24-70mm F2.8 GM II": .embedded,
        "ILCE-7M3|FE 35mm F1.8": .embedded,
        "iPhone 17 Pro|iPhone 17 Pro back triple camera 16.891mm f/2.8": .nobody,
        "GR II|GR LENS": .nobody,
        "Canon EOS R6 Mark III|RF28-70mm F2 L USM": .coreImage,
        "GFX100RF|": .coreImage,
        "LEICA Q3|SUMMILUX 1:1.7/28 ASPH.": .coreImage,
        "DC-S1|LUMIX S 50/F1.4": .coreImage,
        "DC-S1M2|28-105mm F2.8 DG DN | Art 024": .coreImage,
        "NIKON Z6_3|NIKKOR Z 70-200mm f/2.8 VR S": .coreImage,
        "NIKON Z 7_2|NIKKOR Z 24-120mm f/4 S": .coreImage,
        "NIKON Z 7_2|NIKKOR Z 24-70mm f/4 S": .coreImage,
        "E-300|Olympus Zuiko Digital 14-45mm F3.5-5.6": .nobody,
    ]

    /// The pictures the registration bars were measured on, by file name. Those bars line the correction up against another
    /// picture of the same frame, patch by patch, which takes texture and light: a night frame from the same camera and
    /// lens misses them with nothing wrong (two A7 III frames did, 2026-12-22), so they are held on these alone.
    static let registered: Set<String> = [
        "5676846937.arw", "9218571104.arw", "DSC03710.ARW", "DSC03733.ARW", "IMG_9826.DNG", "R0030139.DNG", "R0030032.DNG", "8153398483.cr3",
        "DSCF1220.RAF", "L1026319.DNG", "L1026367.DNG", "L1026368.DNG", "2186891362.rw2", "P2319446.RW2", "9143972759.nef",
        "_DSC0897.NEF", "_DSC2439.NEF", "_DSC2663.NEF", "_DSC2704.NEF", "_DSC2715.NEF", "_DSC8127.NEF", "_DSC8683.NEF", "sample1.orf",
    ]

    /// Who corrects it, or nil for a pair nobody measured.
    static func expected(_ camera: String, _ lens: String) -> Corrector? {
        func trim(_ s: String) -> String {
            var t = Substring(s)
            while let c = t.first, c == " " || c == "\0" { t.removeFirst() }
            while let c = t.last, c == " " || c == "\0" { t.removeLast() }
            return String(t)
        }
        return corrector[trim(camera) + "|" + (lens == "(none)" ? "" : trim(lens))]
    }
}
