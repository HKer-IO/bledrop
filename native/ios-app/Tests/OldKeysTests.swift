import XCTest
@testable import Sidepass

final class OldKeysTests: XCTestCase {
    func testWhatCameBeforeV3GoesAndTheRestStays() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("old-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "old-keys-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        for account in OldKeys.accounts { try KeychainStore.save(account: account, data: Data("x".utf8)) }
        for name in OldKeys.files + ["other"] { try Data("x".utf8).write(to: dir.appendingPathComponent(name)) }
        for key in OldKeys.defaultsKeys + ["known_pcs_v3", "last_pc_key"] { defaults.set("x", forKey: key) }

        OldKeys.drop(in: dir, defaults: defaults)
        OldKeys.drop(in: dir, defaults: defaults) // nothing left: no error

        for account in OldKeys.accounts { XCTAssertNil(KeychainStore.load(account: account), account) }
        for name in OldKeys.files { XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("other").path))
        for key in OldKeys.defaultsKeys { XCTAssertNil(defaults.object(forKey: key), key) }
        XCTAssertNotNil(defaults.object(forKey: "known_pcs_v3"))
        XCTAssertNotNil(defaults.object(forKey: "last_pc_key"))
    }

    func testTheEmptiedOldFolderGoesToo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("old-keys-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("pins.json"))
        OldKeys.drop(in: dir, defaults: UserDefaults(suiteName: "old-keys-empty")!)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }
}
