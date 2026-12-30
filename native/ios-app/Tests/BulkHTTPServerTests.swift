import BledropProtocol
import Network
import XCTest
@testable import Sidepass

final class BulkHTTPServerTests: XCTestCase {
    /// A client may send its request line in more than one segment. The server waits for the
    /// whole line before it answers, and serves the body.
    func testARequestLineInTwoPiecesIsServed() async throws {
        let server = BulkHTTPServer(body: Data("hello".utf8), path: "/b/abc")
        try await server.start()
        defer { server.stop() }
        let reply = try await fetch(port: server.port, pieces: ["GET /b/a", "bc HTTP/1.1\r\nHost: x\r\n\r\n"])
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200 OK"), reply)
        XCTAssertTrue(reply.hasSuffix("hello"), reply)
    }

    func testAnotherPathIsNotServed() async throws {
        let server = BulkHTTPServer(body: Data("hello".utf8), path: "/b/abc")
        try await server.start()
        defer { server.stop() }
        let reply = try await fetch(port: server.port, pieces: ["GET /b/xyz HTTP/1.1\r\n\r\n"])
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 404"), reply)
    }

    private func fetchBody(port: NWEndpoint.Port) async throws -> Data {
        let reply = try await fetchData(port: port, pieces: ["GET /b/abc HTTP/1.1\r\n\r\n"])
        guard let end = reply.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
        return reply[end.upperBound...]
    }

    private func fetch(port: NWEndpoint.Port, pieces: [String]) async throws -> String {
        String(decoding: try await fetchData(port: port, pieces: pieces), as: UTF8.self)
    }

    private func fetchData(port: NWEndpoint.Port, pieces: [String]) async throws -> Data {
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        connection.start(queue: .global())
        for (i, piece) in pieces.enumerated() {
            if i > 0 { try await Task.sleep(nanoseconds: 200_000_000) }
            connection.send(content: Data(piece.utf8), completion: .idempotent)
        }
        var reply = Data()
        while true {
            let (data, done): (Data?, Bool) = await withCheckedContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    cont.resume(returning: (data, complete || error != nil))
                }
            }
            if let data { reply.append(data) }
            if done { break }
        }
        connection.cancel()
        return reply
    }
}
