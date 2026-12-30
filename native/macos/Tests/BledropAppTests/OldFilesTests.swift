import XCTest
@testable import BledropApp

final class OldFilesTests: XCTestCase {
    func testOldKeysAndPinsGoAndV3StateStays() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bledrop-old-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let kept = ["pairs.json", "device_id", "status.txt", "receive.lock"]
        for name in IdentityStore.oldFiles + kept {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        IdentityStore.dropOldFiles(in: dir)
        IdentityStore.dropOldFiles(in: dir) // nothing left: no error
        for name in IdentityStore.oldFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
        for name in kept {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
    }
}
