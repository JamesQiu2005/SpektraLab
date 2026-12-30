// The queue owns pictures as well as frames. A frame may also be read by
// an agent preview or shared across two libraries under different row IDs.
import Foundation

struct LibraryLocks<Picture: Hashable> {
    private let frames: Set<UUID>
    private let pictures: Set<Picture>

    init(activeFrames: [UUID], queuedFrames: [UUID], queuedPictures: Set<Picture>) {
        frames = Set(activeFrames).union(queuedFrames)
        pictures = queuedPictures
    }

    func contains(picture: Picture, frame: UUID?) -> Bool {
        pictures.contains(picture) || frame.map(frames.contains) == true
    }
}

struct LibraryVisit {
    let source: UUID?
    let revision: Int

    func matches(_ selected: UUID?, _ current: Int) -> Bool {
        source != nil && selected == source && current == revision
    }
}

// Placement records outlive their original files. Only clean up the app's
// own generated recipe, never a directory, symlink or arbitrary stored path.
enum LibraryRecipe {
    case pair, double

    func remove(_ file: URL, folder: URL, id: String) {
        let key = self == .pair ? "pair" : "double"
        let kind = self == .pair ? "half_frame_pair" : "double_exposure"
        guard UUID(uuidString: id) != nil,
              file.pathExtension == "spektra" + key,
              file.standardizedFileURL.deletingLastPathComponent().path == folder.standardizedFileURL.path,
              (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false,
              let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = json["spektralab"] as? [String: Any],
              payload["kind"] as? String == kind, payload[key] as? String == id else { return }
        _ = unlink(file.path)
    }
}
