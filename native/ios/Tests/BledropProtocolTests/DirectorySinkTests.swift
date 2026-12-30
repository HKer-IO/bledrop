import CryptoKit
import XCTest
@testable import BledropProtocol

final class DirectorySinkTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sink-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func item(_ name: String, _ data: Data) -> TransferItem {
        TransferItem(name: name, size: UInt64(data.count), sha256: Data(SHA256.hash(data: data)))
    }

    private func listing() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// Files show under their names only once published, and nothing else is left.
    func testFilesAppearOnlyOnPublish() throws {
        let a = Data("alpha".utf8), b = Data("beta".utf8)
        let sink = try DirectorySink(directory: folder, items: [item("a.txt", a), item("b.txt", b)])
        let out1 = try sink.open(index: 0, item: item("a.txt", a))
        try out1.write(contentsOf: a)
        try out1.close()
        let out2 = try sink.open(index: 1, item: item("b.txt", b))
        try out2.write(contentsOf: b)
        try out2.close()
        XCTAssertFalse(try listing().contains("a.txt"), "named before publish")
        try sink.publish()
        XCTAssertEqual(["a.txt", "b.txt"], try listing())
        XCTAssertEqual(a, try Data(contentsOf: folder.appendingPathComponent("a.txt")))
        XCTAssertEqual(sink.written.map(\.lastPathComponent), ["a.txt", "b.txt"])
    }

    func testDiscardLeavesNothing() throws {
        let a = Data("alpha".utf8)
        let sink = try DirectorySink(directory: folder, items: [item("a.txt", a)])
        let out = try sink.open(index: 0, item: item("a.txt", a))
        try out.write(contentsOf: a)
        try out.close()
        sink.discard()
        XCTAssertEqual([], try listing())
    }

    func testUnsafeNamesAreRefused() {
        for name in ["", "../x", "a/b", "..", "a\\b"] {
            XCTAssertThrowsError(try DirectorySink(directory: folder, items: [item(name, Data())]), name)
        }
    }

    private func stage(_ sink: DirectorySink, _ files: [(String, Data)]) throws {
        for (i, (name, data)) in files.enumerated() {
            let out = try sink.open(index: i, item: item(name, data))
            try out.write(contentsOf: data)
            try out.close()
        }
    }

    /// A link planted under the file's name is neither written through nor replaced.
    func testALinkUnderTheNameIsNotFollowed() throws {
        let a = Data("alpha".utf8)
        let sink = try DirectorySink(directory: folder, items: [item("a.txt", a)])
        let target = folder.appendingPathComponent("elsewhere")
        try Data("keep".utf8).write(to: target)
        let link = folder.appendingPathComponent("a.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try stage(sink, [("a.txt", a)])
        try sink.publish()
        XCTAssertEqual(Data("keep".utf8), try Data(contentsOf: target))
        XCTAssertEqual(target.path, try FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertEqual(a, try Data(contentsOf: folder.appendingPathComponent("a 2.txt")))
        XCTAssertEqual(sink.written.map(\.lastPathComponent), ["a 2.txt"])
    }

    func testDuplicateNamesAreRefused() {
        XCTAssertThrowsError(try DirectorySink(directory: folder, items: [item("IMG.HEIC", Data()), item("img.heic", Data())]))
        // The same name in two Unicode spellings: one file on the Mac's disks.
        XCTAssertThrowsError(try DirectorySink(directory: folder, items: [item("caf\u{e9}.txt", Data()), item("cafe\u{301}.txt", Data())]))
    }

    /// A move that fails part way takes back the files already placed and leaves the user's alone.
    func testAMoveThatFailsPartWayLeavesNothingNew() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let report = folder.appendingPathComponent("report.pdf")
        try Data("mine".utf8).write(to: report)
        let a = Data("new".utf8), b = Data("b".utf8)
        let sink = try DirectorySink(directory: folder, items: [item("report.pdf", a), item("b.txt", b)])
        try stage(sink, [("report.pdf", a), ("b.txt", b)])
        // The second file's staged copy goes missing, so its move fails after the first is in.
        for name in try listing() where name.hasPrefix(DirectorySink.stagingPrefix) {
            let url = folder.appendingPathComponent(name)
            if (try? Data(contentsOf: url)) == b { try FileManager.default.removeItem(at: url) }
        }
        XCTAssertThrowsError(try sink.publish())
        sink.discard()
        XCTAssertEqual(Data("mine".utf8), try Data(contentsOf: report))
        XCTAssertEqual(["report.pdf"], try listing())
        XCTAssertEqual([], sink.written)
    }

    /// The user's files stay as they were; each new one takes the next free name before its extension.
    func testKeepsBothWithTheNextFreeName() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in [("notes.txt", "mine"), ("notes 2.txt", "mine too"), ("Makefile", "make")] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        let notes = Data("new notes".utf8), make = Data("new make".utf8), photo = Data("jpeg".utf8)
        let files = [("notes.txt", notes), ("Makefile", make), ("photo.jpg", photo)]
        let sink = try DirectorySink(directory: folder, items: files.map { item($0.0, $0.1) })
        try stage(sink, files)
        try sink.publish()
        XCTAssertEqual(sink.written.map(\.lastPathComponent), ["notes 3.txt", "Makefile 2", "photo.jpg"])
        XCTAssertEqual(Data("mine".utf8), try Data(contentsOf: folder.appendingPathComponent("notes.txt")))
        XCTAssertEqual(Data("mine too".utf8), try Data(contentsOf: folder.appendingPathComponent("notes 2.txt")))
        XCTAssertEqual(Data("make".utf8), try Data(contentsOf: folder.appendingPathComponent("Makefile")))
        XCTAssertEqual(notes, try Data(contentsOf: folder.appendingPathComponent("notes 3.txt")))
        XCTAssertEqual(make, try Data(contentsOf: folder.appendingPathComponent("Makefile 2")))
        XCTAssertEqual(photo, try Data(contentsOf: folder.appendingPathComponent("photo.jpg")))
        XCTAssertEqual(["Makefile", "Makefile 2", "notes 2.txt", "notes 3.txt", "notes.txt", "photo.jpg"], try listing())
    }

    func testStaleStagingIsRemoved() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent(".bledrop-tmp-0011223344556677"))
        try Data().write(to: folder.appendingPathComponent("kept.txt"))
        DirectorySink.removeStale(in: folder)
        XCTAssertEqual(["kept.txt"], try listing())
    }

    /// A name ending in a number keeps it: the new file never takes the name of another one.
    func testANameEndingInANumberKeepsIt() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: folder.appendingPathComponent("IMG 2.jpg"))
        let a = Data("A".utf8), b = Data("B".utf8)
        let sink = try DirectorySink(directory: folder, items: [item("IMG 2.jpg", a), item("IMG 3.jpg", b)])
        for (i, (name, data)) in [("IMG 2.jpg", a), ("IMG 3.jpg", b)].enumerated() {
            let out = try sink.open(index: i, item: item(name, data))
            try out.write(contentsOf: data)
            try out.close()
        }
        try sink.publish()
        XCTAssertEqual(a, try Data(contentsOf: folder.appendingPathComponent("IMG 2 2.jpg")))
        XCTAssertEqual(b, try Data(contentsOf: folder.appendingPathComponent("IMG 3.jpg")))
    }
}
