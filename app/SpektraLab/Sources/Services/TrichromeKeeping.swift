import CoreImage
import Foundation
import ImageIO

extension Trichrome {
    func layout(for photos: [LibraryFrame]) -> TrichromeLayout? {
        guard let size = photos.first?.developSize, photos.map(\.id) == captures.map(\.frame),
              photos.allSatisfy({ !$0.isComposite && !$0.isDemo && $0.developSize == size }) else { return nil }
        return TrichromeLayout(size: CGSize(width: size.width, height: size.height),
                               shifts: captures.map { CGPoint(x: $0.x, y: $0.y) })
    }

    /// A disposable small guide for the library while the first develop runs.
    /// Only the three originals are ever handed to the engine.
    func preview(_ photos: [LibraryFrame], layout: TrichromeLayout, size: PixelSize) -> CIImage? {
        var result: CIImage?
        for (i, photo) in photos.enumerated() {
            guard let url = ThumbnailStore.url(for: photo.picture),
                  let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 2048
                  ] as CFDictionary) else { return nil }
            let placed = PiecePlacer.place(CIImage(cgImage: image), cut: .default, quarterTurns: 0,
                                           window: layout.windows[i], size: CGSize(width: size.width, height: size.height))
            let band = placed.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: i == 0 ? 1 : 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: i == 1 ? 1 : 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: i == 2 ? 1 : 0, w: 0)
            ])
            result = result.map { band.applyingFilter(DoubleGuide.addition, parameters: [kCIInputBackgroundImageKey: $0]) } ?? band
        }
        return result
    }

    func guide(_ photos: [LibraryFrame], layout: TrichromeLayout, size: PixelSize, in folder: URL) throws -> URL? {
        guard let result = preview(photos, layout: layout, size: size), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("trichrome-\(UUID().uuidString).jpg")
        let context = DoubleGuide.context()
        defer { context.clearCaches() }
        try context.writeJPEGRepresentation(of: result, to: url, colorSpace: space)
        return url
    }
}

extension AppServices {
    func makeTrichrome(_ project: Trichrome) -> UUID? {
        let photos = project.captures.compactMap { library.frame($0.frame) }
        guard let first = photos.first, let layout = project.layout(for: photos),
              photos.allSatisfy({ $0.developSource != nil && darkroom.isHere($0) }) else { return nil }
        let size = PixelSize(width: Int(layout.size.width), height: Int(layout.size.height))
        let folder = library.persistence == nil ? FileManager.default.temporaryDirectory : ImportService.previews
        guard let guide = try? project.guide(photos, layout: layout, size: size.scaled(toLongEdge: 1280), in: folder) else { return nil }
        var look = first.edit.asDoubleLook
        look.filmOff = nil
        look.filmEdge.active = false
        look.layers = nil
        look.solvedEV = nil
        look.decode = DecodeSettings()
        let id = UUID()
        var number = 1
        while library.frames.contains(where: { $0.fileName == "Trichrome \(number)" }) { number += 1 }
        let item = LibraryFrame(id: id, fileName: "Trichrome \(number)", captureDate: first.captureDate,
                                camera: first.camera, exposure: first.exposure, originalSize: size,
                                previewSize: size.scaled(toLongEdge: settings.previewLongEdge), isRAW: false,
                                source: .copiedIn, picture: .file(guide), edit: look,
                                importedAt: first.importedAt.addingTimeInterval(0.001), trichrome: project)
        library.add([item])
        if !isSnapshot {
            develop(id)
            Task { await macLibrary.placeTrichrome(id) }
        }
        return id
    }
}
