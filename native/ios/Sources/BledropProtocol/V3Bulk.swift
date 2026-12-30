import CryptoKit
import Foundation

/// The body of a v3 files send (`SPEC.md` §8.3): the items' bytes end to end, cut
/// into 64 KiB chunks, each sealed with AES-256-GCM under the session's bulk key. Chunk `i`
/// has nonce `0^32 ‖ i (u64 BE)` and one byte of associated data, 1 on the last chunk.
/// The key comes from the core (`v3_send`, `v3_recv_msg`); this only seals and opens.
public enum V3Bulk {
    public static let chunk = 65_536
    public static let tagLength = 16
    public static let maxPlaintext: UInt64 = 1 << 40

    /// How many chunks carry `plain` bytes: at least one, so an empty body still has a tag.
    public static func chunks(_ plain: UInt64) -> UInt64 {
        max(1, (plain + UInt64(chunk) - 1) / UInt64(chunk))
    }

    /// The sealed body's length for `plain` bytes of items.
    public static func bodyLength(_ plain: UInt64) -> UInt64 {
        plain + UInt64(tagLength) * chunks(plain)
    }

    static func nonce(_ index: UInt64) -> AES.GCM.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: index.bigEndian) { bytes.append(contentsOf: $0) }
        return try! AES.GCM.Nonce(data: bytes)
    }

    public static func seal(key: SymmetricKey, index: UInt64, last: Bool, _ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce(index), authenticating: Data([last ? 1 : 0]))
        return box.ciphertext + box.tag
    }

    public static func open(key: SymmetricKey, index: UInt64, last: Bool, _ sealed: Data) throws -> Data {
        guard sealed.count >= tagLength else { throw ProtocolError.badLength }
        let sealed = Data(sealed)
        let box = try AES.GCM.SealedBox(
            nonce: nonce(index), ciphertext: sealed.prefix(sealed.count - tagLength), tag: sealed.suffix(tagLength)
        )
        do {
            return try AES.GCM.open(box, using: key, authenticating: Data([last ? 1 : 0]))
        } catch {
            throw ProtocolError.invalidEnvelope
        }
    }

    /// Seals a body from plaintext pieces of any size. They must add up to `plain`.
    public final class Sealer {
        private let key: SymmetricKey
        private let plain: UInt64
        private let sink: (Data) throws -> Void
        private var index: UInt64 = 0
        private var taken: UInt64 = 0
        private var held = Data()

        public init(key: Data, plain: UInt64, sink: @escaping (Data) throws -> Void) throws {
            guard key.count == 32 else { throw ProtocolError.invalidEnvelope }
            guard plain <= maxPlaintext else { throw ProtocolError.tooLarge }
            self.key = SymmetricKey(data: key)
            self.plain = plain
            self.sink = sink
        }

        public func write(_ piece: Data) throws {
            taken += UInt64(piece.count)
            guard taken <= plain else { throw ProtocolError.badLength }
            var at = piece.startIndex
            while at < piece.endIndex {
                let take = min(chunk - held.count, piece.endIndex - at)
                held.append(piece[at..<(at + take)])
                at += take
                // A full chunk goes now unless it is the last, which `finish` seals.
                let consumed = taken - UInt64(piece.endIndex - at)
                if held.count == chunk, consumed < plain { try seal(last: false) }
            }
        }

        public func finish() throws {
            guard taken == plain else { throw ProtocolError.badLength }
            try seal(last: true)
        }

        private func seal(last: Bool) throws {
            try sink(try V3Bulk.seal(key: key, index: index, last: last, held))
            held = Data()
            index += 1
        }
    }

    /// Opens a body from sealed pieces of any size, for an offer of `plain` bytes. Each chunk
    /// is checked as it completes; `finish` says whether the body was whole.
    public final class Opener {
        private let key: SymmetricKey
        private let count: UInt64
        private let plain: UInt64
        private let sink: (Data) throws -> Void
        private var index: UInt64 = 0
        private var held = Data()

        public init(key: Data, plain: UInt64, sink: @escaping (Data) throws -> Void) throws {
            guard key.count == 32 else { throw ProtocolError.invalidEnvelope }
            guard plain <= maxPlaintext else { throw ProtocolError.tooLarge }
            self.key = SymmetricKey(data: key)
            self.plain = plain
            count = V3Bulk.chunks(plain)
            self.sink = sink
        }

        private func chunkPlain(_ i: UInt64) -> Int {
            i + 1 < count ? chunk : Int(plain - (count - 1) * UInt64(chunk))
        }

        public func write(_ piece: Data) throws {
            var at = piece.startIndex
            while at < piece.endIndex {
                guard index < count else { throw ProtocolError.tooLarge }
                let want = chunkPlain(index) + tagLength
                let take = min(want - held.count, piece.endIndex - at)
                held.append(piece[at..<(at + take)])
                at += take
                if held.count == want {
                    try sink(try V3Bulk.open(key: key, index: index, last: index + 1 == count, held))
                    held = Data()
                    index += 1
                }
            }
        }

        public func finish() throws {
            guard index == count else { throw ProtocolError.badLength }
        }
    }

    /// One GET's body, sealed from held files as it goes out. A file that is no longer the
    /// size it was offered at ends the body short, so the receiver keeps nothing.
    public final class Streamed {
        private let files: [HeldFile]
        private let piece: Int
        private var sealer: Sealer!
        private var out = Data()
        private var index = 0
        private var at: UInt64 = 0
        private var done = false

        public init(files: [HeldFile], key: Data, piece: Int = 256 * 1024) throws {
            self.files = files
            self.piece = piece
            sealer = try Sealer(key: key, plain: files.reduce(0) { $0 + $1.size }) { [unowned self] in out.append($0) }
        }

        /// The body's next bytes, or nil once the last chunk has gone out.
        public func next() throws -> Data? {
            while out.isEmpty {
                if done { return nil }
                guard index < files.count else {
                    try sealer.finish()
                    done = true
                    continue
                }
                let file = files[index]
                var buffer = Data(count: Int(min(UInt64(piece), max(file.size - at, 1))))
                let n = try buffer.withUnsafeMutableBytes { try file.read(at: at, into: $0) }
                if at < file.size {
                    guard n > 0 else { throw FileChangedSize() }
                    try sealer.write(buffer.prefix(n))
                    at += UInt64(n)
                } else {
                    guard n == 0 else { throw FileChangedSize() }
                    index += 1
                    at = 0
                }
            }
            defer { out = Data() }
            return out
        }
    }
}

/// The `at` entry for `{via: "l2cap"}`: the body moves on the offer's own CoC (§8.6).
public let v3AtL2CAP = "l2cap"

/// A files offer's own CoC, held open while the user decides (`SPEC.md` §8.6). The
/// channel's thread waits in `decision(within:)`; the app either fetches over it with
/// `fetch()` or lets it go with `close()`.
public final class V3CocFetch: @unchecked Sendable, Equatable {
    private let lock = NSCondition()
    private var asked: AsyncThrowingStream<Data, Error>.Continuation?
    private var done = false
    /// Set by the channel: stops it, for a fetch the app gave up on.
    public var cancel: () -> Void = {}

    public init() {}

    public static func == (a: V3CocFetch, b: V3CocFetch) -> Bool { a === b }

    /// The BULK records' bodies, in order, once the channel has written FETCH. Ends when the
    /// sender closes the channel. Only the first call fetches; a later one ends at once.
    public func fetch() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            lock.lock()
            defer { lock.unlock() }
            guard !done else {
                continuation.finish(throwing: V3CocClosed())
                return
            }
            done = true
            asked = continuation
            continuation.onTermination = { [weak self] why in
                if case .cancelled = why { self?.cancel() }
            }
            lock.broadcast()
        }
    }

    /// No fetch over this channel: Decline, Ignore, or a fetch done over HTTP.
    public func close() {
        lock.lock()
        done = true
        lock.broadcast()
        lock.unlock()
    }

    /// For the channel's thread: where to pass the body, or nil when it closes unfetched.
    public func decision(within timeout: TimeInterval) -> AsyncThrowingStream<Data, Error>.Continuation? {
        let until = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while !done {
            if !lock.wait(until: until) {
                done = true
                return nil
            }
        }
        return asked
    }
}

/// The offer's channel was already closed when the fetch asked for it.
public struct V3CocClosed: Error, CustomStringConvertible {
    public init() {}
    public var description: String { "the offer's channel is closed" }
}

/// A v3 files offer as the receiver's prompt and fetch need it (`SPEC.md` §8).
public struct V3FilesOffer: Equatable {
    /// The pair record's name when it came PAIRED, else what the sender typed.
    public let from: String
    /// The pair record's `device_id` when it came PAIRED: only then is the sender known.
    public let senderId: Data?
    public let items: [TransferItem]
    /// The `http` URLs it may be fetched from, and `v3AtL2CAP` for its own CoC (§8.6).
    public let at: [String]
    public let bulkKey: Data
    /// When it arrived: the sender serves it for 90 s from about then (§8.4).
    public let arrived: Date
    /// The offer's CoC, held open for a fetch over it (§8.6); nil when the offer named none.
    public let coc: V3CocFetch?

    public init(
        from: String, senderId: Data?, items: [TransferItem], at: [String], bulkKey: Data, arrived: Date = Date(),
        coc: V3CocFetch? = nil
    ) {
        self.from = from
        self.senderId = senderId
        self.items = items
        self.at = at
        self.bulkKey = bulkKey
        self.arrived = arrived
        self.coc = coc
    }

    /// The offer's locations as the prompts word them.
    var locations: [TransferLocation] {
        at.map { $0 == v3AtL2CAP ? TransferLocation(via: "l2cap") : TransferLocation(via: "http", url: $0) }
    }

    /// How long after it arrived an offer can still be fetched: the sender's 90 s hold, less a
    /// margin for the fetch to begin.
    public static let fetchableFor: TimeInterval = 85

    public var expired: Bool { Date().timeIntervalSince(arrived) > Self.fetchableFor }

    /// The offer as the prompts know a transfer. The sender's key is its pair's device id, or
    /// none when it came ANON.
    public var transferOffer: TransferOffer {
        TransferOffer(message: message, senderId: senderId ?? Data(), at: locations, items: items, v3: self)
    }

    public var plain: UInt64 { items.reduce(0) { $0 + $1.size } }
    public var bodyLength: UInt64 { V3Bulk.bodyLength(plain) }

    /// The offer as a prompt words a transfer.
    public var message: Message {
        return Message(from: from, payload: .transfer(transferOfferSummary(items: items, at: locations, total: plain)))
    }
}

/// How long a v3 fetch may take to reach the sender before the offer's CoC is tried (§8.6).
public let v3ConnectTimeout: TimeInterval = 3

/// Fetches a v3 files body after Accept straight into `sink`, which is published only once
/// every chunk opened and every file is whole: from the first URL the address policy passes,
/// then, when none answered, over the offer's own CoC (§8.6). The CoC is let go once a fetch
/// over HTTP began. On any failure `sink` is discarded and the error thrown.
public func acceptV3Files(
    _ offer: V3FilesOffer,
    sink: FileSink,
    progress: ((UInt64, UInt64) -> Void)? = nil
) async throws {
    var failed: Error = ProtocolError.invalidEnvelope
    if let url = offer.at.first(where: { $0.hasPrefix("http://") && classifyBulkHTTPURL($0) == .localConfirm }) {
        var began = false
        do {
            try await fetchBody(url: url, total: offer.bodyLength, sink: sink, connectTimeout: v3ConnectTimeout) { body in
                began = true
                offer.coc?.close()
                try await receiveV3Files(offer, body: body, sink: sink, progress: progress)
            }
            return
        } catch {
            if began || offer.coc == nil { throw error }
            failed = error
        }
    }
    guard let coc = offer.coc else {
        sink.discard()
        throw failed
    }
    try await receiveV3Files(offer, body: coc.fetch(), sink: sink, progress: progress)
}

/// The body of `acceptV3Files` once the bytes are flowing.
public func receiveV3Files<Body: AsyncSequence>(
    _ offer: V3FilesOffer,
    body: Body,
    sink: FileSink,
    progress: ((UInt64, UInt64) -> Void)? = nil
) async throws where Body.Element == Data {
    do {
        guard !offer.items.isEmpty else { throw ProtocolError.invalidEnvelope }
        for item in offer.items {
            let name = item.name
            if name.isEmpty || name == "." || name.contains("..")
                || name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" || $0 == "\0" })
            {
                throw ProtocolError.invalidEnvelope
            }
        }
        var sum: UInt64 = 0
        for item in offer.items {
            let (s, over) = sum.addingReportingOverflow(item.size)
            guard !over else { throw ProtocolError.badLength }
            sum = s
        }
        let files = FileSplitter(items: offer.items, sink: sink)
        do {
            let opener = try V3Bulk.Opener(key: offer.bulkKey, plain: sum, sink: files.write)
            let total = V3Bulk.bodyLength(sum)
            var fetched: UInt64 = 0
            progress?(0, total)
            for try await piece in body {
                guard !piece.isEmpty else { continue }
                fetched += UInt64(piece.count)
                if fetched > total { throw ProtocolError.tooLarge }
                try opener.write(piece)
                progress?(fetched, total)
            }
            try opener.finish()
            try files.settle()
            guard files.complete else { throw ProtocolError.badLength }
        } catch {
            files.abandon()
            throw error
        }
        try sink.publish()
    } catch {
        sink.discard()
        throw error
    }
}
