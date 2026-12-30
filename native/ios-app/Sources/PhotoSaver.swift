import Foundation
import Photos
import UniformTypeIdentifiers
import os

/// Received photos and videos go to Photos, as AirDrop's do; every other file stays in the
/// app's folder in Files. Access is add-only: Sidepass cannot see the library.
enum PhotoSaver {
    /// What Photos takes a file as, by its name; nil for a file that stays in Files. Only the
    /// formats Photos opens: an SVG or a PSD is an image, and Photos refuses it.
    nonisolated static func kind(of name: String) -> PHAssetResourceType? {
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return nil }
        let photos: [UTType] = [.jpeg, .png, .heic, .heif, .gif, .tiff, .webP, .bmp, .rawImage]
        let videos: [UTType] = [.mpeg4Movie, .quickTimeMovie]
        if photos.contains(where: { type.conforms(to: $0) }) { return .photo }
        if videos.contains(where: { type.conforms(to: $0) }) { return .video }
        return nil
    }

    /// Where `inPhotos` of `total` saved files ended up.
    enum Place: Equatable {
        case files, photos, both
    }

    nonisolated static func place(inPhotos: Int, of total: Int) -> Place {
        inPhotos == 0 ? .files : inPhotos == total ? .photos : .both
    }

    /// Moves the photos and videos among `files` into Photos, one by one: one Photos refuses
    /// stays where it is. Asks for add-only access the first time; with none, all stay.
    /// Returns how many moved.
    static func moveMedia(_ files: [URL]) async -> Int {
        let media = files.compactMap { url in kind(of: url.lastPathComponent).map { (url, $0) } }
        guard !media.isEmpty else { return 0 }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            log.notice("photos: no access (\(status.rawValue, privacy: .public)); kept in Files")
            return 0
        }
        var moved = 0
        for (url, type) in media {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = url.lastPathComponent
                    PHAssetCreationRequest.forAsset().addResource(with: type, fileURL: url, options: options)
                }
                try? FileManager.default.removeItem(at: url)
                moved += 1
            } catch {
                log.notice("photos: refused a file (\(error.localizedDescription, privacy: .public)); kept in Files")
            }
        }
        return moved
    }

    private static let log = Logger(subsystem: "org.bledrop.nearlink", category: "photos")
}
