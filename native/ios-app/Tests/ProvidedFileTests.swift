import XCTest
@testable import Sidepass

final class ProvidedFileTests: XCTestCase {
    /// Our copies go once the share is over; a file the user picked elsewhere never does.
    func testOnlyOurCopiesAreRemoved() throws {
        let tmp = FileManager.default.temporaryDirectory
        let folder = tmp.appendingPathComponent("provided-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("IMG_1.HEIC")
        try Data("photo".utf8).write(to: copy)

        let mine = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("provided-\(UUID().uuidString).txt")
        try Data("keep".utf8).write(to: mine)
        defer { try? FileManager.default.removeItem(at: mine) }
        // Named like a copy, but not in our temporary folder.
        let lookalikeFolder = mine.deletingLastPathComponent().appendingPathComponent("provided-x")
        try FileManager.default.createDirectory(at: lookalikeFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lookalikeFolder) }
        let lookalike = lookalikeFolder.appendingPathComponent("a.txt")
        try Data("keep".utf8).write(to: lookalike)

        removeProvided([copy, mine, lookalike])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "our copy stayed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path), "the user's file went")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lookalike.path), "a file outside tmp went")
    }

    /// A seal still reading keeps the copies until it is done.
    func testRemovalWaitsForTheSeal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("provided-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("IMG_2.HEIC")
        try Data("photo".utf8).write(to: copy)
        ProvidedCopies.reading {
            removeProvided([copy])
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "removed under the seal")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "kept after the seal")
    }
}
