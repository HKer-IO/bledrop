import CryptoKit
import Foundation
import XCTest

@testable import BledropProtocol

final class V3BulkTests: XCTestCase {
    typealias Sink = Fakes.Sink
    typealias Dribble = Fakes.Dribble

    struct Case: Decodable {
        let plainLen: Int
        let bodyLen: Int
        let bodySha256: String
        let lastTag: String
        let body: String?
    }

    struct Vector: Decodable {
        let bulkKey: String
        let chunk: Int
        let cases: [Case]
    }

    static let vector: Vector = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../../vectors/v3-files.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Vector.self, from: Data(contentsOf: url))
    }()

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func unhex(_ s: String) -> Data {
        var out = Data()
        var it = s.makeIterator()
        while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
        return out
    }

    func pattern(_ n: Int) -> Data { Data((0..<n).map { UInt8($0 % 251) }) }

    func seal(_ plain: Data, key: Data, piece: Int) throws -> Data {
        var body = Data()
        let s = try V3Bulk.Sealer(key: key, plain: UInt64(plain.count)) { body.append($0) }
        var at = 0
        while at < plain.count {
            let n = min(piece, plain.count - at)
            try s.write(plain.subdata(in: at..<(at + n)))
            at += n
        }
        try s.finish()
        return body
    }

    func testTheSealerMakesTheRustCoresVectorBodies() throws {
        let v = Self.vector
        XCTAssertEqual(v.chunk, V3Bulk.chunk)
        let key = Self.unhex(v.bulkKey)
        for c in v.cases {
            for piece in [1000, V3Bulk.chunk, 1 << 20] {
                let body = try seal(pattern(c.plainLen), key: key, piece: piece)
                XCTAssertEqual(body.count, c.bodyLen)
                XCTAssertEqual(UInt64(body.count), V3Bulk.bodyLength(UInt64(c.plainLen)))
                XCTAssertEqual(Self.hex(Data(SHA256.hash(data: body))), c.bodySha256, "plain \(c.plainLen)")
                XCTAssertEqual(Self.hex(body.suffix(16)), c.lastTag)
                if let whole = c.body { XCTAssertEqual(Self.hex(body), whole) }
            }
        }
    }

    func offer(_ files: [(String, Data)], key: Data) -> V3FilesOffer {
        V3FilesOffer(
            from: "akyl", senderId: Data(repeating: 2, count: 16), items: files.map { TransferItem(name: $0.0, size: UInt64($0.1.count), sha256: nil) },
            at: ["http://192.168.1.27:4000/v3/00112233445566778899aabbccddeeff"], bulkKey: key
        )
    }

    func testABodyInAnyPiecesLandsAsItsFilesAndIsPublishedOnce() async throws {
        let key = Data(repeating: 7, count: 32)
        let files = [("a.txt", Data("hello".utf8)), ("empty", Data()), ("big.bin", pattern(150_001))]
        let body = try seal(files.map(\.1).reduce(Data(), +), key: key, piece: 4096)
        for piece in [1, 13, 4096, 1 << 20] {
            let sink = Sink()
            try await receiveV3Files(offer(files, key: key), body: Dribble(bytes: body, piece: piece), sink: sink)
            XCTAssertEqual(sink.published, 1)
            XCTAssertEqual(sink.discarded, 0)
            XCTAssertEqual(sink.staged.map(\.0), files.map(\.0))
            XCTAssertEqual(sink.staged.map(\.1.data), files.map(\.1))
        }
    }

    func testACutFlippedOrWrongKeyBodyIsDiscardedAndNeverPublished() async throws {
        let key = Data(repeating: 7, count: 32)
        let files = [("big.bin", pattern(2 * V3Bulk.chunk + 10))]
        let body = try seal(files[0].1, key: key, piece: 9999)
        var flipped = body
        flipped[3] ^= 1
        let one = V3Bulk.chunk + V3Bulk.tagLength
        for (bad, why) in [
            (body.prefix(2 * one), "cut at a chunk edge"), (flipped, "flipped"), (body + Data([0]), "longer"),
        ] {
            let sink = Sink()
            do {
                try await receiveV3Files(offer(files, key: key), body: Dribble(bytes: Data(bad), piece: 5000), sink: sink)
                XCTFail("\(why) was accepted")
            } catch {}
            XCTAssertEqual(sink.published, 0, why)
            XCTAssertEqual(sink.discarded, 1, why)
        }
        let sink = Sink()
        do {
            try await receiveV3Files(offer(files, key: Data(repeating: 8, count: 32)), body: Dribble(bytes: body, piece: 5000), sink: sink)
            XCTFail("another key was accepted")
        } catch {}
        XCTAssertEqual(sink.published, 0)
    }

    func testAnOfferWithAnUnsafeNameIsRefusedBeforeAnything() async throws {
        let key = Data(repeating: 7, count: 32)
        let sink = Sink()
        do {
            try await receiveV3Files(offer([("../x", Data("a".utf8))], key: key), body: Dribble(bytes: Data(), piece: 1), sink: sink)
            XCTFail("accepted")
        } catch {}
        XCTAssertTrue(sink.staged.isEmpty)
        XCTAssertEqual(sink.discarded, 1)
    }

    /// Plays the offer's channel: once FETCH is asked, passes `body` on in 16 KiB records.
    func serveCoc(_ coc: V3CocFetch, _ body: Data) -> Thread {
        let t = Thread {
            guard let out = coc.decision(within: 5) else { return }
            var at = 0
            while at < body.count {
                let n = min(16384, body.count - at)
                out.yield(body.subdata(in: at..<(at + n)))
                at += n
            }
            out.finish()
        }
        t.start()
        return t
    }

    func testABodyComesOverTheCocWhenNoUrlCanBeFetched() async throws {
        let key = Data(repeating: 5, count: 32)
        let a = pattern(150_000)
        let items = [TransferItem(name: "a.bin", size: UInt64(a.count), sha256: nil)]
        // Loopback fails the address policy: the fetch goes to the CoC.
        let coc = V3CocFetch()
        let offer = V3FilesOffer(
            from: "akyl", senderId: nil, items: items, at: ["http://127.0.0.1:9/v3/00", v3AtL2CAP], bulkKey: key, coc: coc
        )
        XCTAssertEqual(offer.transferOffer.at.map(\.via), ["http", "l2cap"])
        _ = serveCoc(coc, try seal(a, key: key, piece: 70_000))
        let sink = Sink()
        var seen: UInt64 = 0
        try await acceptV3Files(offer, sink: sink) { done, _ in seen = done }
        XCTAssertEqual(sink.published, 1)
        XCTAssertEqual(sink.staged.map(\.0), ["a.bin"])
        XCTAssertEqual(sink.staged.first?.1.data, a)
        XCTAssertEqual(seen, V3Bulk.bodyLength(UInt64(a.count)))
        // The one fetch is spent: a second ends at once.
        var again = 0
        do {
            for try await _ in coc.fetch() { again += 1 }
            XCTFail("fetched twice")
        } catch is V3CocClosed {}
        XCTAssertEqual(again, 0)
    }

    func testACocCutShortLeavesNothingAndACloseNeverFetches() async throws {
        let key = Data(repeating: 5, count: 32)
        let a = pattern(150_000)
        let items = [TransferItem(name: "a.bin", size: UInt64(a.count), sha256: nil)]
        let coc = V3CocFetch()
        let offer = V3FilesOffer(from: "akyl", senderId: nil, items: items, at: [v3AtL2CAP], bulkKey: key, coc: coc)
        _ = serveCoc(coc, try seal(a, key: key, piece: 70_000).prefix(70_000))
        let sink = Sink()
        do {
            try await acceptV3Files(offer, sink: sink)
            XCTFail("accepted a cut body")
        } catch {}
        XCTAssertEqual(sink.published, 0)
        XCTAssertGreaterThan(sink.discarded, 0)

        // Closed (Decline, or a fetch over HTTP): the channel's wait ends with no fetch.
        let closed = V3CocFetch()
        closed.close()
        XCTAssertNil(closed.decision(within: 1))
        // Nobody decides: the wait ends at its hold.
        XCTAssertNil(V3CocFetch().decision(within: 0.2))
    }

    func testAFilesOfferIsPutToThePromptsAsATransferThatCarriesIt() {
        let items = [TransferItem(name: "a.txt", size: 5, sha256: nil)]
        let anon = V3FilesOffer(from: "akyl", senderId: nil, items: items, at: ["http://192.168.1.5:9/v3/00"], bulkKey: Data(count: 32))
        let t = anon.transferOffer
        XCTAssertEqual(t.v3, anon)
        XCTAssertEqual(t.items, items)
        XCTAssertEqual(t.at.first?.url, "http://192.168.1.5:9/v3/00")
        XCTAssertTrue(t.senderId.isEmpty)
        let paired = V3FilesOffer(from: "akyl", senderId: Data(repeating: 7, count: 16), items: items, at: [], bulkKey: Data(count: 32))
        XCTAssertEqual(paired.transferOffer.senderId, Data(repeating: 7, count: 16))
        XCTAssertFalse(paired.expired)
        let old = V3FilesOffer(from: "akyl", senderId: nil, items: items, at: [], bulkKey: Data(count: 32), arrived: Date(timeIntervalSinceNow: -86))
        XCTAssertTrue(old.expired)
    }
}
