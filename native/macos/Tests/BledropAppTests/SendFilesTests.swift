import BledropProtocol
import CryptoKit
import XCTest
@testable import BledropApp

final class SendFilesTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("send-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func get(_ server: BulkHTTPServer, _ path: String) async throws -> (Data, Int) {
        let url = URL(string: "http://127.0.0.1:\(server.port.rawValue)\(path)")!
        let (body, response) = try await URLSession.shared.data(from: url)
        return (body, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private func open(_ body: Data, key: Data, plain: UInt64) throws -> Data {
        var out = Data()
        let opener = try V3Bulk.Opener(key: key, plain: plain) { out += $0 }
        try opener.write(body)
        try opener.finish()
        return out
    }

    /// The offer's body (`SPEC.md` §8.4): nothing before the session armed it, then
    /// exactly the chosen files, sealed under its key, and only once.
    func testServesTheHeldFilesOnceArmedAndOnlyOnce() async throws {
        // Bigger than one read from disk and one piece on the wire.
        let photo = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let notes = Data("notes".utf8)
        let held = try HeldFiles([try file("photo.bin", photo), try file("notes.txt", notes)])
        defer { held.close() }
        XCTAssertEqual(held.items, [
            TransferItem(name: "photo.bin", size: UInt64(photo.count), sha256: nil),
            TransferItem(name: "notes.txt", size: UInt64(notes.count), sha256: nil),
        ])
        let slot = BulkHTTPServer.V3Slot(held)
        let server = BulkHTTPServer(v3: slot)
        try await server.start()
        defer { server.stop() }
        let (_, missing) = try await get(server, "/elsewhere")
        XCTAssertEqual(missing, 404)
        let early = try? await get(server, server.path)
        XCTAssertNotEqual(early?.1, 200, "served before the key was in")
        XCTAssertEqual(server.fetch, .waiting)

        let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        slot.arm(key)
        let (body, status) = try await get(server, server.path)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(UInt64(body.count), server.length)
        XCTAssertEqual(try open(body, key: key, plain: held.plain), photo + notes)
        // The client can finish reading just before the server hears the last piece went out.
        for _ in 0..<40 where server.fetch != .served { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(server.fetch, .served)
        let again = try? await get(server, server.path)
        XCTAssertNotEqual(again?.1, 200, "served twice")
    }

    func testHeldFilesRefuseNothingToSend() throws {
        XCTAssertThrowsError(try HeldFiles([try file("empty.txt", Data())])) { XCTAssertEqual($0 as? SendError, .emptyFiles) }
        XCTAssertThrowsError(try HeldFiles([folder]))
    }
}
