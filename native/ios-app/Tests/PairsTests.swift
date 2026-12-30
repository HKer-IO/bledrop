import XCTest
import BledropV3

/// The pair records' auto-accept switch (`SPEC.md` §8.5), in the `pairs.json` that
/// bledropd and the Mac keep too.
final class PairsTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pairs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testAutoAcceptIsReadAsBledropdWritesItAndOffUnlessSaidSo() throws {
        // As `bledrop_host::pairs` writes it: the key only on a record it is on for.
        let file = """
            {"pairs": {
              "aa000000000000000000000000000000": {"name": "akyl", "psk": "01", "created": 1, "auto_files": true},
              "bb000000000000000000000000000000": {"name": "Studio", "psk": "02", "created": 2}
            }}
            """
        try Data(file.utf8).write(to: dir.appendingPathComponent("pairs.json"))
        let pairs = V3Pairs(dir: dir)
        XCTAssertEqual(true, pairs.get("aa000000000000000000000000000000")?.autoFiles)
        XCTAssertEqual(false, pairs.get("bb000000000000000000000000000000")?.autoFiles)
    }

    func testTheSwitchChangesOnePairAndANewPairingTurnsItOff() throws {
        let pairs = V3Pairs(dir: dir)
        try pairs.put(V3Pair(deviceId: "aa", name: "akyl", psk: "01", created: 1))
        try pairs.put(V3Pair(deviceId: "bb", name: "Studio", psk: "02", created: 2))
        XCTAssertEqual(false, pairs.get("aa")?.autoFiles)

        XCTAssertTrue(try pairs.setAutoFiles("aa", true))
        XCTAssertEqual(true, pairs.get("aa")?.autoFiles)
        XCTAssertEqual(false, pairs.get("bb")?.autoFiles)
        XCTAssertEqual("01", pairs.get("aa")?.psk)
        XCTAssertFalse(try pairs.setAutoFiles("cc", true))

        // Pairing again with the same peer replaces the record, switch and all.
        try pairs.put(V3Pair(deviceId: "aa", name: "akyl", psk: "03", created: 3))
        XCTAssertEqual(false, pairs.get("aa")?.autoFiles)

        try pairs.setAutoFiles("aa", true)
        try pairs.setAutoFiles("aa", false)
        let raw = try String(contentsOf: dir.appendingPathComponent("pairs.json"), encoding: .utf8)
        XCTAssertFalse(raw.contains("auto_files"), raw)
    }
}
