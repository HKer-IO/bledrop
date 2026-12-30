import Photos
import XCTest
@testable import Sidepass

/// Received photos and videos go to Photos, as AirDrop's do; every other file stays in Files.
final class PhotoSaverTests: XCTestCase {
    func testPhotosAndVideosGoToPhotos() {
        XCTAssertEqual(PhotoSaver.kind(of: "IMG_0001.HEIC"), .photo)
        XCTAssertEqual(PhotoSaver.kind(of: "beach.jpg"), .photo)
        XCTAssertEqual(PhotoSaver.kind(of: "shot (1).png"), .photo)
        XCTAssertEqual(PhotoSaver.kind(of: "clip.MOV"), .video)
        XCTAssertEqual(PhotoSaver.kind(of: "clip.mp4"), .video)
    }

    func testOtherFilesStayInFiles() {
        for name in ["notes.txt", "report.pdf", "drawing.svg", "layers.psd", "archive.zip", "noext", ".jpg-not"] {
            XCTAssertNil(PhotoSaver.kind(of: name), name)
        }
    }

    func testTheNoteNamesWhereTheyWent() {
        XCTAssertEqual(PhotoSaver.place(inPhotos: 0, of: 2), .files)
        XCTAssertEqual(PhotoSaver.place(inPhotos: 2, of: 2), .photos)
        XCTAssertEqual(PhotoSaver.place(inPhotos: 1, of: 2), .both)
    }
}
