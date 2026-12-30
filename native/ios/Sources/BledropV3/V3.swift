import BledropBLE
import BledropCoreC
import BledropProtocol
import CoreBluetooth
import Foundation
import Security

/// v3 (`SPEC.md`) on the Mac and the phone: the Rust core does the protocol, this file moves its
/// records over CoreBluetooth and keeps the pair records.

public struct V3Error: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }

    /// What the core says of a code that is not 6 digits (`pair::parse_code`).
    public static let codeFormat = "the code is 6 digits"
    /// The channel ended under a read: the other side, or the link under it, went away.
    public static let channelClosed = "the other side closed the channel"
}

/// A send that failed before its message went out: the receiver has nothing.
public struct V3Unsent: Error, CustomStringConvertible {
    public let cause: Error
    public init(_ cause: Error) { self.cause = cause }
    public var description: String { "\(cause)" }
}

/// The Rust core: one JSON request, one JSON reply (`native/core/src/ffi.rs`).
public enum Core {
    /// The `ok` value of the reply. Throws with the core's `err`.
    public static func ask(_ request: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: request)
        var outLen = 0
        let out = data.withUnsafeBytes { raw in
            bledrop_call(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &outLen)
        }
        guard let out else { throw V3Error("the core gave no reply") }
        let reply = Data(bytes: out, count: outLen)
        bledrop_free(out, outLen)
        guard let root = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw V3Error("the core's reply is not an object")
        }
        if let err = root["err"] as? String { throw V3Error(err) }
        return root["ok"] as? [String: Any] ?? [:]
    }
}

extension Data {
    public var hex: String { map { String(format: "%02x", $0) }.joined() }

    public init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b)
            i = j
        }
        self.init(bytes)
    }
}

public struct V3Pair {
    public let deviceId: String
    public let name: String
    public let psk: String
    public let created: UInt64
    /// Files from this peer are fetched with no prompt (`SPEC.md` §8.5). Off until
    /// the user turns it on; a new pairing starts with it off.
    public let autoFiles: Bool

    public init(deviceId: String, name: String, psk: String, created: UInt64, autoFiles: Bool = false) {
        self.deviceId = deviceId
        self.name = name
        self.psk = psk
        self.created = created
        self.autoFiles = autoFiles
    }
}

/// This machine's `device_id` and its pair records: `device_id` and `pairs.json` (0600)
/// in the config folder, the same files bledropd keeps on Linux.
public final class V3Pairs: @unchecked Sendable {
    private let dir: URL
    private let lock = NSLock()

    public init(dir: URL) { self.dir = dir }

    private var pairsURL: URL { dir.appendingPathComponent("pairs.json") }

    public var deviceId: String {
        lock.lock()
        defer { lock.unlock() }
        let url = dir.appendingPathComponent("device_id")
        if let raw = try? String(contentsOf: url, encoding: .utf8),
           let id = Data(hex: raw.trimmingCharacters(in: .whitespacesAndNewlines)), id.count == 16
        {
            return id.hex
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return "" }
        let id = Data(bytes).hex
        writePrivate(url, Data("\(id)\n".utf8))
        return id
    }

    private func read() -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: pairsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pairs = root["pairs"] as? [String: [String: Any]]
        else { return [:] }
        return pairs
    }

    private func pair(_ id: String, _ v: [String: Any]) -> V3Pair? {
        guard let name = v["name"] as? String, let psk = v["psk"] as? String else { return nil }
        return V3Pair(
            deviceId: id, name: name, psk: psk, created: (v["created"] as? NSNumber)?.uint64Value ?? 0,
            autoFiles: (v["auto_files"] as? Bool) ?? false
        )
    }

    public func all() -> [V3Pair] {
        lock.lock()
        defer { lock.unlock() }
        return read().compactMap { pair($0.key, $0.value) }.sorted { $0.created < $1.created }
    }

    public func get(_ deviceId: String) -> V3Pair? {
        lock.lock()
        defer { lock.unlock() }
        return read()[deviceId].flatMap { pair(deviceId, $0) }
    }

    /// As `read`, for a change: a file that is there and does not read as pairs is an error,
    /// so a damaged pairs.json is never written over with only the new record.
    private func readForChange() throws -> [String: [String: Any]] {
        guard FileManager.default.fileExists(atPath: pairsURL.path) else { return [:] }
        guard let data = try? Data(contentsOf: pairsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pairs = root["pairs"] as? [String: [String: Any]]
        else { throw V3Error("\(pairsURL.path) does not read as pairs; fix or move it, then pair again") }
        return pairs
    }

    public func put(_ p: V3Pair) throws {
        lock.lock()
        defer { lock.unlock() }
        var pairs = try readForChange()
        var record: [String: Any] = ["name": p.name, "psk": p.psk, "created": p.created]
        if p.autoFiles { record["auto_files"] = true }
        pairs[p.deviceId] = record
        writePrivate(pairsURL, try JSONSerialization.data(withJSONObject: ["pairs": pairs], options: [.prettyPrinted, .sortedKeys]))
    }

    /// Turns auto-accept for files on or off for one pair. False when there is no such pair.
    @discardableResult
    public func setAutoFiles(_ deviceId: String, _ on: Bool) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var pairs = try readForChange()
        guard var record = pairs[deviceId] else { return false }
        record["auto_files"] = on ? true : nil
        pairs[deviceId] = record
        writePrivate(pairsURL, try JSONSerialization.data(withJSONObject: ["pairs": pairs], options: [.prettyPrinted, .sortedKeys]))
        return true
    }

    public func remove(_ deviceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var pairs = try readForChange()
        pairs[deviceId] = nil
        writePrivate(pairsURL, try JSONSerialization.data(withJSONObject: ["pairs": pairs], options: [.prettyPrinted, .sortedKeys]))
    }

    private func writePrivate(_ url: URL, _ data: Data) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension("tmp")
        FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }
}

/// One v3 channel, read and written with blocking calls on its own threads. Its streams are
/// never scheduled on a run loop, so a read waits for bytes.
public final class V3Channel: @unchecked Sendable {
    private let input: InputStream
    private let output: OutputStream
    /// What owns the streams (the CBL2CAPChannel), kept alive with them.
    private let owner: AnyObject?
    private let lock = NSCondition()
    private var buf = Data()
    private var closed = false
    /// How it was reached, for the logs: "l2cap" or "lan <address>".
    public let carrier: String

    public convenience init(_ channel: CBL2CAPChannel) {
        self.init(input: channel.inputStream, output: channel.outputStream, owner: channel, carrier: "l2cap", opened: false)
    }

    /// A TCP connection a receiver accepted (`V3LanListener`), its preamble already read. The
    /// streams own the socket and close it.
    convenience init?(socket fd: Int32, carrier: String) {
        var read: Unmanaged<CFReadStream>?
        var write: Unmanaged<CFWriteStream>?
        CFStreamCreatePairWithSocket(kCFAllocatorDefault, fd, &read, &write)
        guard let input = read?.takeRetainedValue() as InputStream?, let output = write?.takeRetainedValue() as OutputStream? else { return nil }
        input.setProperty(kCFBooleanTrue, forKey: Stream.PropertyKey(kCFStreamPropertyShouldCloseNativeSocket as String))
        output.setProperty(kCFBooleanTrue, forKey: Stream.PropertyKey(kCFStreamPropertyShouldCloseNativeSocket as String))
        self.init(input: input, output: output, owner: nil, carrier: carrier, opened: false)
        // A write before the stream has opened can be lost: wait for it, as overLan does.
        let until = Date().addingTimeInterval(1)
        while output.streamStatus == .opening || output.streamStatus == .notOpen, Date() < until {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    private init(input: InputStream, output: OutputStream, owner: AnyObject?, carrier: String, opened: Bool) {
        (self.input, self.output, self.owner, self.carrier) = (input, output, owner, carrier)
        if !opened {
            input.open()
            output.open()
        }
        Thread { [self] in
            var tmp = [UInt8](repeating: 0, count: 2048)
            while true {
                let n = input.read(&tmp, maxLength: tmp.count)
                lock.lock()
                if n <= 0 {
                    closed = true
                    lock.broadcast()
                    lock.unlock()
                    return
                }
                buf.append(contentsOf: tmp[0..<n])
                lock.broadcast()
                lock.unlock()
            }
        }.start()
    }

    /// A TCP connection to the receiver over the local network (`SPEC.md` §4.1),
    /// its preamble written: with INFO's token when `token`, else with none, which only a
    /// paired send or a RESUME gets past. Each address gets `wait` seconds to connect. Nil
    /// when INFO offers no LAN or none connects. Blocking: call it off the main thread.
    public static func overLan(_ info: V3Info, token: Bool, wait: TimeInterval = 1) -> V3Channel? {
        guard let lan = info.lan else { return nil }
        for addr in lan.addrs {
            var inp: InputStream?
            var out: OutputStream?
            Stream.getStreamsToHost(withName: addr, port: Int(lan.port), inputStream: &inp, outputStream: &out)
            guard let inp, let out else { continue }
            inp.open()
            out.open()
            let until = Date().addingTimeInterval(wait)
            while out.streamStatus == .opening || out.streamStatus == .notOpen, Date() < until {
                Thread.sleep(forTimeInterval: 0.01)
            }
            guard out.streamStatus == .open || out.streamStatus == .writing else {
                inp.close()
                out.close()
                continue
            }
            let ch = V3Channel(input: inp, output: out, owner: nil, carrier: "lan \(addr)", opened: true)
            do {
                try ch.write(token ? lan.preamble : V3Lan.noToken)
                return ch
            } catch {
                ch.close()
            }
        }
        return nil
    }

    public func write(_ record: Data) throws {
        let out = output
        var offset = 0
        while offset < record.count {
            let n = record.withUnsafeBytes { raw -> Int in
                let base = raw.bindMemory(to: UInt8.self).baseAddress! + offset
                return out.write(base, maxLength: min(512, record.count - offset))
            }
            if n <= 0 { throw V3Error("write: \(String(describing: out.streamError))") }
            offset += n
        }
    }

    /// The next record as (kind, body), within `timeout` seconds.
    public func next(_ timeout: TimeInterval) throws -> (Int, Data) {
        let until = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while true {
            if buf.count >= 4 {
                let b = [UInt8](buf.prefix(4))
                let len = Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
                if len > 16384 { throw V3Error("record of \(len) bytes") }
                if buf.count >= 4 + len {
                    let body = Data(buf[buf.startIndex + 4..<buf.startIndex + 4 + len])
                    buf = Data(buf.dropFirst(4 + len))
                    return (Int(b[0]), body)
                }
            }
            if closed { throw V3Error(V3Error.channelClosed) }
            if !lock.wait(until: until) { throw V3Error("no record in \(Int(timeout)) s") }
        }
    }

    /// A record already here or arriving within `timeout`, or nil when none came. A close
    /// still throws, so the caller hears it at once rather than after a write and a wait.
    public func pending(_ timeout: TimeInterval) throws -> (Int, Data)? {
        do {
            return try next(timeout)
        } catch {
            lock.lock()
            defer { lock.unlock() }
            if closed { throw error }
            return nil
        }
    }

    public func close() {
        input.close()
        output.close()
    }
}

/// [`V3Channel.overLan`] from async code: it blocks while it connects.
public func v3OverLan(_ info: V3Info, token: Bool) async -> V3Channel? {
    (try? await offMain { V3Channel.overLan(info, token: token) }) ?? nil
}

/// INFO's `lan` block (`SPEC.md` §3): where the receiver listens on the local
/// network, and the preamble with this read's token.
public struct V3Lan: Sendable {
    public let port: UInt16
    public let addrs: [String]
    public let preamble: Data
    /// The preamble with no token: a paired send or a RESUME on a cached INFO (§4.1).
    public static let noToken = Data("BDv3".utf8) + Data(count: 8)
}

/// Records whose bodies the core does not seal (`SPEC.md` §4, §8.6).
public enum V3Record {
    /// Receiver → sender, empty: send the files body now.
    public static let fetch = 0x06
    /// Sender → receiver: a piece of the files body.
    public static let bulk = 0x07
    /// The most a record's body holds.
    public static let maxBody = 16384

    /// `kind (1) | length (3, big-endian) | body`.
    public static func make(_ kind: Int, _ body: Data) -> Data {
        precondition(body.count <= maxBody)
        var out = Data([UInt8(kind), UInt8(body.count >> 16 & 0xff), UInt8(body.count >> 8 & 0xff), UInt8(body.count & 0xff)])
        out.append(body)
        return out
    }
}

/// What the receiver tells the app besides messages.
public enum V3Event {
    /// Show `code` until `.pairEnded` for the same `link`. `decline` ends the pairing.
    case pairCode(link: Int, from: String, code: String, decline: () -> Void)
    case pairEnded(link: Int, from: String, paired: Bool)
}

/// The v3 receiver (`SPEC.md` §4–§6) on the peripheral's extra channel: HELLO, MSG,
/// then an ACK, or a pairing. A message reaches the prompts as the `Incoming` they know:
/// a PAIRED one named by its pair record, a paired link as a trusted one.
public final class V3Receiver: ExtraChannel, @unchecked Sendable {
    public static let info = CBUUID(string: "6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001")

    public let pairs: V3Pairs
    /// Queues a message for the prompts; false when they are full.
    public var deliver: (Incoming) -> Bool = { _ in false }
    /// A files offer (`SPEC.md` §8), and what to answer it. Left nil, files are
    /// answered `unsupported`, and the sender may offer them over v1/v2.
    public var deliverFiles: ((V3FilesOffer) -> V3FilesAnswer)?
    public var events: (V3Event) -> Void = { _ in }
    /// Peers whose pairing requests the user declined lately (§5.4).
    public let declines = V3Declines()
    private var info = Data()
    private var links = 0
    /// Files offers holding their CoCs open (`SPEC.md` §8.6).
    private var openOffers = 0
    private let lock = NSLock()
    /// At most this many offers hold their CoCs at once; the next is answered busy.
    static let maxOpenOffers = 4
    /// How long an offer's CoC waits for the user: the sender's hold.
    static let offerHold: TimeInterval = 90

    public init(pairs: V3Pairs) { self.pairs = pairs }

    public var characteristic: CBUUID { Self.info }

    /// The listener on the local network (`SPEC.md` §4.1), while the app has it on.
    private var lan: V3LanListener?

    /// Listens on the local network too: INFO then carries LAN and a fresh token per read, and
    /// a paired sender can come straight over TCP. iOS suspends a listener in the background,
    /// so a phone calls this only while in the foreground (§4.1).
    public func startLan() {
        lock.lock()
        let listener = lan ?? V3LanListener { [weak self] ch, near, peer in self?.serveTcp(ch, near: near, peer: peer) }
        lan = listener
        lock.unlock()
        listener.start()
    }

    public func stopLan() {
        lock.lock()
        let listener = lan
        lock.unlock()
        listener?.stop()
    }

    /// INFO for one GATT read by `peer`: with LAN and a token while listening (`lan_gate`).
    public func read(_ base: Data, peer: String) -> Data {
        guard let lan, lan.listening != nil,
              let got = try? Core.ask(["op": "v3_lan_info", "info": base.hex, "peer": peer]),
              let hex = got["info"] as? String, let value = Data(hex: hex)
        else { return base }
        return value
    }

    /// Unpaired messages and pairing are taken while receiving.
    public func value(psm: UInt16) -> Data {
        var v = Data([0x03, 0x03, UInt8(psm & 0xff), UInt8(psm >> 8)])
        v.append(Data(hex: pairs.deviceId) ?? Data(count: 16))
        lock.lock()
        info = v
        lock.unlock()
        return v
    }

    public func serve(_ channel: CBL2CAPChannel) {
        lock.lock()
        links += 1
        let link = links
        let info = self.info
        lock.unlock()
        let peer = channel.peer.identifier.uuidString
        Thread { [self] in
            let ch = V3Channel(channel)
            defer {
                Thread.sleep(forTimeInterval: 0.3)
                ch.close()
            }
            do {
                try session(ch, link: link, peer: peer, info: info, near: true)
            } catch {
                fputs("bledrop: v3 \(link) ended: \(error)\n", stderr)
            }
        }.start()
    }

    /// A session over TCP (`V3LanListener`), on its thread. `near`: it showed a good token;
    /// without one only a paired message is taken (§4.1).
    func serveTcp(_ ch: V3Channel, near: Bool, peer: String) {
        lock.lock()
        links += 1
        let link = links
        let info = self.info
        lock.unlock()
        defer {
            Thread.sleep(forTimeInterval: 0.3)
            ch.close()
        }
        do {
            try session(ch, link: link, peer: peer, info: info, near: near)
        } catch {
            fputs("bledrop: v3 \(link) over tcp ended: \(error)\n", stderr)
        }
    }

    private func session(_ ch: V3Channel, link: Int, peer: String, info: Data, near: Bool) throws {
        let t0 = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }
        let hello = try Core.ask(["op": "v3_recv_hello", "info": info.hex, "l2cap": true, "near": near])
        try ch.write(Data(hex: hello["record"] as! String)!)
        let (kind, body) = try ch.next(10)
        let keys = pairs.all().map { ["device_id": $0.deviceId, "psk": $0.psk] }
        let got = try Core.ask([
            "op": "v3_recv_msg", "session": hello["session"]!, "kind": kind, "record": body.hex, "pairs": keys,
        ])
        switch got["incoming"] as? String {
        case "message":
            let pair = (got["paired"] as? String).flatMap { pairs.get($0) }
            let status: Int
            var held: (coc: V3CocFetch, total: UInt64)?
            if got["t"] as? String == "files" {
                // The offer's CoC stays open for a fetch over it, at most maxOpenOffers at once.
                let overCoc = (got["at"] as? [String])?.contains(v3AtL2CAP) == true
                let coc = overCoc ? claimOffer() : nil
                if overCoc && coc == nil {
                    status = V3FilesAnswer.busy.rawValue
                } else if let deliverFiles, let offer = Self.filesOffer(got, pair, coc: coc) {
                    status = deliverFiles(offer).rawValue
                    if let coc, status == 0 { held = (coc, offer.bodyLength) }
                } else {
                    status = 1
                }
                if coc != nil && held == nil { releaseOffer() }
            } else {
                status = deliver(incoming(got, pair)) ? 0 : 3
            }
            let queued = status == 0
            do {
                let ack = try Core.ask(["op": "v3_recv_ack", "session": got["session"]!, "status": status])
                try ch.write(Data(hex: ack["record"] as! String)!)
            } catch {
                // The app has the offer already: a fetch over this channel fails now, not never.
                if let held {
                    held.coc.decision(within: 0)?.finish(throwing: V3CocClosed())
                    releaseOffer()
                }
                throw error
            }
            fputs("bledrop: v3 \(link) \(got["t"] ?? "?") \(queued ? "queued" : "busy") (\(pair.map { "paired \($0.name)" } ?? "anon")), ack at \(ms()) ms\n", stderr)
            if let held {
                defer { releaseOffer() }
                fputs("bledrop: v3 \(link) \(serveFetch(ch, held.coc, total: held.total))\n", stderr)
            }
        case "pair":
            try pair(ch, link: link, peer: peer, got)
        default:
            if let record = got["record"] as? String, !record.isEmpty { try ch.write(Data(hex: record)!) }
            fputs("bledrop: v3 \(link) refused \(got["status"] ?? "?") (\(got["why"] ?? ""))\n", stderr)
        }
    }

    private func claimOffer() -> V3CocFetch? {
        lock.lock()
        defer { lock.unlock() }
        guard openOffers < Self.maxOpenOffers else { return nil }
        openOffers += 1
        return V3CocFetch()
    }

    private func releaseOffer() {
        lock.lock()
        openOffers -= 1
        lock.unlock()
    }

    /// Keeps a queued offer's CoC open until the app decides (`SPEC.md` §8.6). A
    /// fetch writes FETCH and passes the BULK records on until all `total` bytes came; then,
    /// as for anything else, the channel closes.
    private func serveFetch(_ ch: V3Channel, _ coc: V3CocFetch, total: UInt64) -> String {
        coc.cancel = { ch.close() }
        guard let body = coc.decision(within: Self.offerHold) else { return "closed with no fetch" }
        var got = 0
        let t0 = Date()
        do {
            try ch.write(V3Record.make(V3Record.fetch, Data()))
            while UInt64(got) < total {
                let (kind, piece) = try ch.next(30)
                guard kind == V3Record.bulk else { throw V3Error("record \(kind) in the body") }
                got += piece.count
                guard UInt64(got) <= total else { throw V3Error("more than the body's \(total) bytes") }
                body.yield(piece)
            }
            body.finish()
            let ms = max(1, msSince(t0))
            return "fetched \(got) bytes over the CoC in \(ms) ms (\(got / ms) KB/s)"
        } catch {
            body.finish(throwing: error)
            return "fetch cut after \(got) of \(total) bytes: \(error)"
        }
    }

    private func pair(_ ch: V3Channel, link: Int, peer: String, _ got: [String: Any]) throws {
        let from = got["from"] as? String ?? "?"
        if declines.blocked(peer, from) {
            let reply = try Core.ask(["op": "v3_recv_decline", "session": got["session"]!])
            try ch.write(Data(hex: reply["record"] as! String)!)
            fputs("bledrop: v3 \(link) pairing from \(from) declined with no code: declined three times lately\n", stderr)
            return
        }
        let code = try Core.ask(["op": "v3_new_code"])["code"] as! String
        let chal = try Core.ask(["op": "v3_recv_challenge", "session": got["session"]!, "code": code])
        try ch.write(Data(hex: chal["record"] as! String)!)
        let session = chal["session"]!
        events(.pairCode(link: link, from: from, code: "\(code.prefix(3)) \(code.dropFirst(3))", decline: { [declines] in
            declines.record(peer, from)
            // The sender hears "declined", not a dropped channel. Off the caller's thread (the
            // notification's), and a moment before the close so the ACK leaves first.
            Thread {
                if let reply = try? Core.ask(["op": "v3_recv_decline", "session": session]),
                   let record = reply["record"] as? String, let bytes = Data(hex: record) {
                    try? ch.write(bytes)
                    Thread.sleep(forTimeInterval: 0.3)
                }
                ch.close()
            }.start()
        }))
        // Benches only: the code belongs on the screen, not in a log.
        if ProcessInfo.processInfo.environment["BLEDROP_LOG_PAIR_CODE"] == "1" {
            fputs("bledrop: v3 \(link) pairing code \(code)\n", stderr)
        }
        var paired = false
        defer { events(.pairEnded(link: link, from: from, paired: paired)) }
        let (k, b) = try ch.next(120)
        let end = try Core.ask(["op": "v3_recv_finish", "session": chal["session"]!, "kind": k, "record": b.hex])
        guard end["end"] as? String == "paired", let id = end["device_id"] as? String else {
            if let record = end["record"] as? String, !record.isEmpty { try ch.write(Data(hex: record)!) }
            fputs("bledrop: v3 \(link) pairing with \(from) failed: \(end["why"] ?? "")\n", stderr)
            return
        }
        let record = V3Pair(
            deviceId: id, name: end["name"] as? String ?? from, psk: end["psk"] as! String,
            created: UInt64(Date().timeIntervalSince1970)
        )
        // Stored before the ACK: the sender is never told paired when this side kept nothing.
        try pairs.put(record)
        try ch.write(Data(hex: end["ack"] as! String)!)
        paired = true
        fputs("bledrop: v3 \(link) paired with \(from)\n", stderr)
        if let first = end["first"] as? [String: Any] { _ = deliver(incoming(first, record)) }
    }

    /// A files payload as the core gave it, with its bulk key.
    static func filesOffer(_ p: [String: Any], _ pair: V3Pair?, coc: V3CocFetch? = nil) -> V3FilesOffer? {
        guard let list = p["items"] as? [[String: Any]], let at = p["at"] as? [String],
              let key = (p["bulk_key"] as? String).flatMap({ Data(hex: $0) })
        else { return nil }
        var items: [TransferItem] = []
        for item in list {
            guard let name = item["name"] as? String, let size = (item["size"] as? NSNumber)?.uint64Value else { return nil }
            items.append(TransferItem(name: name, size: size, sha256: nil))
        }
        return V3FilesOffer(
            from: pair?.name ?? p["from"] as? String ?? "?", senderId: pair.flatMap { Data(hex: $0.deviceId) },
            items: items, at: at, bulkKey: key, coc: coc
        )
    }

    /// A v3 payload as the prompts know it.
    private func incoming(_ p: [String: Any], _ pair: V3Pair?) -> Incoming {
        let from = pair?.name ?? p["from"] as? String ?? "?"
        let body = p["body"] as? String ?? ""
        let id = pair.flatMap { Data(hex: $0.deviceId) }
        switch p["t"] as? String {
        case "url":
            let message = Message(from: from, payload: .url(body))
            if let id { return .link(PairedLink(message: message, senderId: id)) }
            return .classical(message)
        case "secret":
            // No key for ANON: the prompt shows it unverified, since no pair vouches for it.
            return .secret(SecretDecrypt(message: Message(from: from, payload: .secret(body)), senderId: id ?? Data()))
        default:
            // Text from a pair is delivered as a paired message, so the prompt can say so.
            let message = Message(from: from, payload: .text(body))
            if let id { return .link(PairedLink(message: message, senderId: id)) }
            return .classical(message)
        }
    }
}

/// The ACK a files offer gets (§5.3, §8.4).
public enum V3FilesAnswer: Int {
    /// The user will be asked.
    case queued = 0
    /// More than there is room for.
    case tooLarge = 2
    /// Too many offers waiting already.
    case busy = 3
}

/// INFO as the core reads it.
public struct V3Info {
    public let raw: Data
    public let psm: UInt16
    public let deviceId: String
    public let takesPairing: Bool
    /// UNPAIRED: it takes anonymous messages (§3).
    public let takesUnpaired: Bool
    /// Where it listens on the local network, when it does (§4.1).
    public let lan: V3Lan?

    public init(_ raw: Data) throws {
        let parsed = try Core.ask(["op": "v3_info", "info": raw.hex])
        guard let psm = (parsed["psm"] as? NSNumber)?.uint16Value, let id = parsed["device_id"] as? String else {
            throw V3Error("INFO without a PSM")
        }
        self.raw = raw
        self.psm = psm
        deviceId = id
        takesPairing = parsed["pairing"] as? Bool ?? false
        takesUnpaired = parsed["unpaired"] as? Bool ?? false
        if let l = parsed["lan"] as? [String: Any], let port = (l["port"] as? NSNumber)?.uint16Value,
           let addrs = l["addrs"] as? [String], let pre = (l["preamble"] as? String).flatMap({ Data(hex: $0) })
        {
            lan = V3Lan(port: port, addrs: addrs, preamble: pre)
        } else {
            lan = nil
        }
    }
}

/// The v3 sender (`SPEC.md` §5–§6), one session on an open channel. Blocking: run
/// it off the main thread.
public enum V3Sender {
    /// Sends `body` as `t` ("auto", "text", "url" or "secret"): PAIRED with `psk`, ANON
    /// without. Returns the receiver's status name; "queued" is delivered. Throws `V3Unsent`
    /// when it fails before MSG is written: nothing went out, and the caller may try again.
    /// Any later failure may have left the receiver with the message.
    public static func send(_ ch: V3Channel, info: V3Info, t: String, from: String, body: String, psk: String?) throws -> String {
        let sent: [String: Any]
        do {
            let (k, b) = try ch.next(5)
            sent = try Core.ask([
                "op": "v3_send", "info": info.raw.hex, "kind": k, "record": b.hex, "psk": psk ?? NSNull(),
                "t": t, "from": from, "body": body,
            ])
        } catch {
            throw V3Unsent(error)
        }
        try ch.write(Data(hex: sent["record"] as! String)!)
        let (k2, b2) = try ch.next(5)
        let ack = try Core.ask(["op": "v3_read_ack", "session": sent["session"]!, "kind": k2, "record": b2.hex])
        return ack["status"] as? String ?? "?"
    }

    /// Whether an offer can go over v3 at all (§8.1): names, count, size, and room in one
    /// MSG. One that cannot goes over v1/v2.
    public static func canOffer(from: String, items: [TransferItem]) -> Bool {
        let request: [String: Any] = [
            "op": "v3_check_files", "t": "files", "from": from,
            "at": ["http://192.168.0.1:65535/v3/00000000000000000000000000000000"],
            "items": items.map { ["name": $0.name, "size": NSNumber(value: $0.size)] },
        ]
        return (try? Core.ask(request)) != nil
    }

    /// Offers files (§8): PAIRED with `psk`, ANON without. `arm` gets the bulk key as soon as
    /// MSG has made it, before MSG goes out, so the body can be served the moment the
    /// receiver's user accepts. Returns the receiver's status name; "queued" means it asks
    /// its user. Throws `V3Unsent` when nothing went out.
    public static func offerFiles(
        _ ch: V3Channel, info: V3Info, from: String, items: [TransferItem], at: [String], psk: String?,
        arm: (Data) -> Void
    ) throws -> String {
        let sent: [String: Any]
        do {
            let (k, b) = try ch.next(5)
            sent = try Core.ask([
                "op": "v3_send", "info": info.raw.hex, "kind": k, "record": b.hex, "psk": psk ?? NSNull(),
                "t": "files", "from": from, "at": at,
                "items": items.map { ["name": $0.name, "size": NSNumber(value: $0.size)] },
            ])
            guard let key = (sent["bulk_key"] as? String).flatMap({ Data(hex: $0) }) else { throw V3Error("no bulk key") }
            arm(key)
        } catch {
            throw V3Unsent(error)
        }
        try ch.write(Data(hex: sent["record"] as! String)!)
        let (k2, b2) = try ch.next(5)
        let ack = try Core.ask(["op": "v3_read_ack", "session": sent["session"]!, "kind": k2, "record": b2.hex])
        return ack["status"] as? String ?? "?"
    }

    /// Holds a queued files offer's CoC (`SPEC.md` §8.6), blocking, for up to `hold`
    /// seconds: until the receiver writes FETCH or closes the channel (Decline, Ignore, or a
    /// fetch over HTTP). On FETCH `claim` gives the body's pieces, or nil when the one serve
    /// is already taken; they go out as BULK records, and `wrote` hears each record's bytes.
    /// Returns how it ended, for the log; true with it when the whole body went out.
    public static func holdFiles(
        _ ch: V3Channel, hold: TimeInterval, claim: () -> (() throws -> Data?)?, wrote: (Int) -> Void = { _ in }
    ) -> (whole: Bool, how: String) {
        let kind: Int
        do {
            kind = try ch.next(hold).0
        } catch {
            return (false, "no FETCH (\(error))")
        }
        guard kind == V3Record.fetch else { return (false, "record \(kind) in place of FETCH") }
        guard let next = claim() else { return (false, "FETCH after the body was taken") }
        let t0 = Date()
        var sent = 0
        var pending = Data()
        do {
            while let piece = try next() {
                pending.append(piece)
                while pending.count >= V3Record.maxBody {
                    try ch.write(V3Record.make(V3Record.bulk, pending.prefix(V3Record.maxBody)))
                    pending = Data(pending.dropFirst(V3Record.maxBody))
                    sent += V3Record.maxBody
                    wrote(V3Record.maxBody)
                }
            }
            if !pending.isEmpty {
                try ch.write(V3Record.make(V3Record.bulk, pending))
                sent += pending.count
                wrote(pending.count)
            }
        } catch {
            return (false, "body cut after \(sent) bytes: \(error)")
        }
        // The receiver closes once it has it all; closing first could drop the end of the
        // body still on its way (§8.6).
        while (try? ch.next(10)) != nil {}
        let ms = max(1, msSince(t0))
        return (true, "sent \(sent) bytes on the CoC in \(ms) ms (\(sent / ms) KB/s)")
    }

    /// Pairs, asking `askCode` (which may block) for the code the receiver shows. Returns the
    /// PSK; throws when declined, refused, cancelled or mismatched.
    /// `reopen` opens a new channel to the same receiver. With it, a channel that drops while
    /// the user types (an iPhone's link to a stock BlueZ is cut about 5 s in) does not end
    /// the pairing: PAIR_FIN goes on a new one after RESUME (`SPEC.md` §6.1).
    /// `first`, when given, is a secret that rides in PAIR_FIN under the session cipher and is
    /// delivered once the code checks out: "Send secret" to an unpaired device (§6).
    public static func pair(
        _ ch: V3Channel, info: V3Info, from: String, myId: String, first: String? = nil,
        reopen: (() throws -> V3Channel)? = nil, askCode: () -> String?
    ) throws -> String {
        let (k, b) = try ch.next(5)
        let started = try Core.ask([
            "op": "v3_pair", "info": info.raw.hex, "kind": k, "record": b.hex, "from": from, "device_id": myId,
        ])
        try ch.write(Data(hex: started["record"] as! String)!)
        let (k2, b2) = try ch.next(30)
        let step = try Core.ask(["op": "v3_pair_challenge", "session": started["session"]!, "kind": k2, "record": b2.hex])
        switch step["step"] as? String {
        case "challenge": break
        case "declined": throw V3Error("declined")
        default: throw V3Error(step["status"] as? String ?? "refused")
        }
        // A mistyped code is asked for again: the core keeps the session until it parses.
        var answered: [String: Any]?
        while answered == nil {
            guard let code = askCode() else {
                _ = try? Core.ask(["op": "v3_drop", "session": step["session"]!])
                ch.close()
                throw V3Error("cancelled")
            }
            do {
                var request: [String: Any] = ["op": "v3_pair_answer", "session": step["session"]!, "code": code]
                if let first { request["first"] = ["t": "secret", "from": from, "body": first] }
                answered = try Core.ask(request)
            } catch let error as V3Error where error.description == V3Error.codeFormat {
                continue
            }
        }
        let answer = answered!
        let fin = Data(hex: answer["record"] as! String)!
        // A receiver whose user cancelled while this one typed has already said "declined".
        var (k3, b3): (Int, Data)
        do {
            if let early = try ch.pending(0.05) {
                (k3, b3) = early
            } else {
                try ch.write(fin)
                (k3, b3) = try ch.next(5)
            }
        } catch {
            guard let reopen, let resume = (answer["resume"] as? String).flatMap({ Data(hex: $0) }) else {
                _ = try? Core.ask(["op": "v3_drop", "session": answer["session"]!])
                throw error
            }
            ch.close()
            do {
                (k3, b3) = try resumed(reopen, resume + fin)
            } catch {
                _ = try? Core.ask(["op": "v3_drop", "session": answer["session"]!])
                throw error
            }
        }
        let end = try Core.ask(["op": "v3_pair_end", "session": answer["session"]!, "kind": k3, "record": b3.hex])
        switch end["end"] as? String {
        case "paired": return end["psk"] as! String
        case "mismatch": throw V3Error("the code didn't match; nothing was saved")
        default:
            let status = end["status"] as? String ?? "failed"
            throw V3Error(status == "no_run" ? "the code ran out or was cancelled on the other device" : status)
        }
    }

    /// As `pair`, on the first of `channels` that gets as far as asking for the code: a TCP
    /// channel that fails before then (refused, closed, another host at that address, a token
    /// run out) gives way to the next, the CoC (`SPEC.md` §4.1). Once the code was
    /// asked for, a failure is the pairing's.
    public static func pair(
        firstOf channels: [() throws -> V3Channel], info: V3Info, from: String, myId: String, first: String? = nil,
        reopen: (() throws -> V3Channel)? = nil, askCode: () -> String?
    ) throws -> String {
        var lastError: Error = V3Error("no channel")
        for open in channels {
            var asked = false
            let ch: V3Channel
            do { ch = try open() } catch { lastError = error; continue }
            defer { ch.close() }
            do {
                return try pair(ch, info: info, from: from, myId: myId, first: first, reopen: reopen) {
                    asked = true
                    return askCode()
                }
            } catch {
                // The receiver's own answers (declined, pairing off, busy) are its user's:
                // asking again elsewhere would show them a new code they did not want.
                let answered = ["declined", "cancelled", "pairing_off", "busy"].contains((error as? V3Error)?.description ?? "")
                if asked || answered { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    /// RESUME and PAIR_FIN (`records`) on a new channel, and the answer. Its HELLO goes
    /// unused: the run goes on under the session it began in.
    private static func resumed(_ reopen: () throws -> V3Channel, _ records: Data) throws -> (Int, Data) {
        let ch = try reopen()
        defer { ch.close() }
        _ = try ch.next(5)
        try ch.write(records)
        return try ch.next(5)
    }
}

/// Where each paired receiver was last reached: its CoreBluetooth identifier and INFO, for
/// the direct path (`SPEC.md` §5.4). Not secret: a stale entry costs a failed try.
public enum V3Known {
    private static let key = "v3Known"
    /// Where the records live. The phone sets its app group's, which the share extension shares.
    nonisolated(unsafe) public static var defaults = UserDefaults.standard

    /// Where a paired receiver was, its INFO, and its key fingerprint ("" when not yet known).
    public static func get(_ deviceId: String) -> (peripheral: UUID, info: Data, fingerprint: String)? {
        guard let all = defaults.dictionary(forKey: key) as? [String: [String: String]],
              let e = all[deviceId], let p = e["peripheral"].flatMap(UUID.init(uuidString:)),
              let info = e["info"].flatMap(Data.init(hex:))
        else { return nil }
        return (p, info, e["fingerprint"] ?? "")
    }

    public static func remember(_ deviceId: String, peripheral: UUID, info: Data, fingerprint: String) {
        defaults.removeObject(forKey: "v3LanFailed.\(deviceId)")
        var all = defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        // One record per place: a receiver that came back with a new `device_id` (reinstalled)
        // must not leave its old one there for `at` to find.
        all = all.filter { $0.key == deviceId || $0.value["peripheral"] != peripheral.uuidString }
        all[deviceId] = ["peripheral": peripheral.uuidString, "info": info.hex, "fingerprint": fingerprint]
        defaults.set(all, forKey: key)
    }

    /// The paired receiver last reached at `peripheral`: its `device_id` and record.
    public static func at(_ peripheral: UUID) -> (deviceId: String, info: Data, fingerprint: String)? {
        guard let all = defaults.dictionary(forKey: key) as? [String: [String: String]] else { return nil }
        for (id, e) in all where e["peripheral"] == peripheral.uuidString {
            if let info = e["info"].flatMap(Data.init(hex:)) { return (id, info, e["fingerprint"] ?? "") }
        }
        return nil
    }

    /// The paired receiver whose key has this fingerprint, wherever it was last reached: for
    /// one heard under another identifier (a desktop that shows iOS two addresses). Its sends
    /// are under the PSK, so a wrong match only fails.
    public static func with(fingerprint fp: String) -> (deviceId: String, info: Data, fingerprint: String)? {
        guard !fp.isEmpty, let all = defaults.dictionary(forKey: key) as? [String: [String: String]] else { return nil }
        for (id, e) in all where e["fingerprint"] == fp {
            if let info = e["info"].flatMap(Data.init(hex:)) { return (id, info, fp) }
        }
        return nil
    }

    public static func forget(_ deviceId: String) {
        var all = defaults.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        all[deviceId] = nil
        defaults.set(all, forKey: key)
    }

    /// Whether a send straight to this receiver should read INFO again: its kept INFO offers
    /// no local network, and it was last read more than a day ago. A receiver that has
    /// started to listen on TCP (§4.1) is then found to, at the cost of one GATT discovery a
    /// day for one that has not.
    public static func lanCheckDue(_ deviceId: String, info: V3Info) -> Bool {
        if lanFailed(deviceId) { return true }
        guard info.lan == nil else { return false }
        let last = defaults.double(forKey: "v3LanChecked.\(deviceId)")
        return Date().timeIntervalSince1970 - last > 24 * 3600
    }

    /// The kept `lan` block did not answer (the receiver moved, or this device is off its
    /// network): skip TCP until INFO is read again.
    public static func lanFailed(_ deviceId: String) -> Bool {
        defaults.bool(forKey: "v3LanFailed.\(deviceId)")
    }

    public static func markLanFailed(_ deviceId: String) {
        defaults.set(true, forKey: "v3LanFailed.\(deviceId)")
    }

    /// A fresh INFO `raw`, read on `link` after a send: kept when it is the same receiver.
    public static func refresh(_ deviceId: String, peripheral: UUID, raw: Data?) {
        defaults.set(Date().timeIntervalSince1970, forKey: "v3LanChecked.\(deviceId)")
        defaults.removeObject(forKey: "v3LanFailed.\(deviceId)")
        guard let raw, let fresh = try? V3Info(raw), fresh.deviceId == deviceId, let kept = get(deviceId) else { return }
        remember(deviceId, peripheral: peripheral, info: raw, fingerprint: kept.fingerprint)
    }
}

/// Run blocking work off the main actor.
public func offMain<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { cont in
        Thread { cont.resume(with: Result { try body() }) }.start()
    }
}

/// New channels to one receiver for a pairing that resumes (`SPEC.md` §6.1), from
/// the pairing thread. `close()` drops every link it opened.
public final class V3Reopener: @unchecked Sendable {
    private let central: BledropCentral
    private let peripheral: CBPeripheral
    private let psm: UInt16
    private let info: V3Info?
    private let lock = NSLock()
    private var links: [CentralLink] = []
    private var closed = false

    /// With `info`, a receiver on the local network is reached over TCP first: RESUME needs
    /// no token (§4.1).
    public init(central: BledropCentral, peripheral: CBPeripheral, psm: UInt16, info: V3Info? = nil) {
        (self.central, self.peripheral, self.psm, self.info) = (central, peripheral, psm, info)
    }

    /// A new link and channel, for the pairing thread, which this blocks.
    public func open() throws -> V3Channel {
        if let info, let ch = V3Channel.overLan(info, token: false) { return ch }
        return try blockingAwait(timeout: 10) { [self] in
            let link = try await central.connect(peripheral, discover: false)
            // A connect that outlived the pairing (it gave up waiting, and closed this) is
            // dropped here, or its link would stay up with nobody to close it.
            let late = lock.withLock { () -> Bool in
                if !closed { links.append(link) }
                return closed
            }
            if late {
                central.disconnect(link)
                throw V3Error("the pairing ended before the link came up")
            }
            return V3Channel(try await link.openChannel(psm: psm))
        }
    }

    public func close() {
        let opened = lock.withLock { () -> [CentralLink] in
            closed = true
            defer { links = [] }
            return links
        }
        for link in opened { central.disconnect(link) }
    }
}

private final class AwaitBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// `op`'s result, for a thread that may block (the pairing thread, which `offMain` starts),
/// waiting at most `timeout`.
public func blockingAwait<T>(timeout: TimeInterval, _ op: @escaping @Sendable () async throws -> T) throws -> T {
    let box = AwaitBox<T>()
    let done = DispatchSemaphore(value: 0)
    let task = Task {
        do { box.result = .success(try await op()) } catch { box.result = .failure(error) }
        done.signal()
    }
    guard done.wait(timeout: .now() + timeout) == .success, let result = box.result else {
        task.cancel()
        throw V3Error("timed out")
    }
    return try result.get()
}

/// Elapsed milliseconds since `start`.
public func msSince(_ start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }
