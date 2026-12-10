//  keeps_2_5_0_shim.swift — what `keeps_2_5_0_check` needs of two files it does not compile.
//
//  `Services/LibraryPersistence.swift` is compiled whole, so the check reads and writes `library.json` through the
//  app's own coder and its own conversions to and from `LibraryFrame`. Two names it reaches are not the library's:
//  the app's log (`Diagnostics`, which a warning about a shelf goes to) and a frame's kept develop
//  (`Engine/DevelopedPicture.swift`, which imports the engine's stamp and the library's previews). This stands in for
//  them in that compile and nowhere else: the log says nothing, and the develop is its three stored fields, which is
//  all `LibraryFrame` and `StoredFrame.Developed` carry (the file's own struct, as `tools/variant_keep_old.sh` takes
//  it). `ImportService.root` is `persisted_paths_shim.swift`'s, in the system's temporary folder.

import CoreGraphics
import Foundation

enum Log {
    enum Area { case library }
    static func warn(_: Area, _: String, _: [String: Any] = [:]) {}
}

struct DevelopedPicture: Codable, Equatable, Sendable {
    var picture: PictureRef
    var size: PixelSize
    var stamp: String
}

/// What a waiting develop waits for (`Scheduler/SchedulerTypes.swift`, which brings the scheduler with it): only named
/// by `DevelopState`, which the library never writes.
enum WaitReason: String, Codable, Equatable, Sendable { case memory }

/// `LibraryFrame`'s computed reads of three files that bring the film edge's layout and the originals' store with them
/// (`FilmEdge/FilmEdgeResolver.swift`, `Services/Originals.swift`): never asked by the library's coder.
enum FilmFraming {
    static func resolved(_: FilmEdgeSettings, source _: CGSize, photo: Geometry) -> Geometry { photo }
}
extension LibraryFrame {
    var readsFromPhotos: Bool { false }
    var workingCopy: URL { URL(fileURLWithPath: "/dev/null") }
}
extension ImportService {
    nonisolated static var workingCopies: URL { root.appendingPathComponent("WorkingCopies", isDirectory: true) }
}
