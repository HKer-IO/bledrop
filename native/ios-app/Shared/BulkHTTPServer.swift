import BledropProtocol
import Foundation
import Network

/// Ephemeral HTTP/1.1 server that answers GET `path` with a body of `length` bytes. A v3 body
/// is sealed from held files a piece at a time as it goes out, so it can be of any size. A body
/// that throws ends the response where it stood, and that request does not count as fetched.
final class BulkHTTPServer: @unchecked Sendable {
    private enum Source {
        case data(Data)
        case v3(V3Slot)
    }

    private let source: Source
    let path: String
    let length: UInt64
    private var listener: NWListener?
    private let lock = NSLock()
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private(set) var port: NWEndpoint.Port = 0

    private var _requested = false
    private var _sent: UInt64 = 0
    /// The connection whose progress `sent` shows: the one that asked last.
    private var latest: ObjectIdentifier?
    private var _fetched = false
    private var fetchedWaiters: [CheckedContinuation<Void, Never>] = []

    /// A client has asked for the body.
    var requested: Bool { lock.withLock { _requested } }
    /// Body bytes written to the client that asked last.
    var sent: UInt64 { lock.withLock { _sent } }
    /// A client has taken the whole body.
    var fetched: Bool { lock.withLock { _fetched } }

    init(body: Data, path: String = "/b/transfer") {
        source = .data(body)
        self.path = path
        length = UInt64(body.count)
    }

    /// A v3 body (`SPEC.md` §8.3): `slot`'s files sealed under the key the session
    /// arms it with, served to one GET only.
    init(v3 slot: V3Slot, path: String) {
        source = .v3(slot)
        self.path = path
        length = V3Bulk.bodyLength(slot.files.reduce(0) { $0 + $1.size })
    }

    /// Listens, or throws. A listener the system holds in `.waiting` (Local Network access
    /// denied, no interface) fails after `startWithin`, so a send never hangs here.
    func start(within startWithin: TimeInterval = 10) async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let finish: @Sendable (Error?) -> Void = { error in
                guard once.claim() else { return }
                if let error {
                    listener.cancel()
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port { self.port = p }
                    finish(nil)
                case .failed(let error):
                    finish(error)
                case .cancelled:
                    finish(CancellationError())
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            listener.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + startWithin) {
                finish(NWError.posix(.ETIMEDOUT))
            }
        }
    }

    /// Stops listening and drops every client, including one in the middle of the body.
    func stop() {
        listener?.cancel()
        listener = nil
        let all = lock.withLock { () -> [NWConnection] in
            let all = Array(clients.values)
            clients.removeAll()
            return all
        }
        all.forEach { $0.cancel() }
    }

    /// Returns once a client has taken the whole body. Never returns if none does.
    func waitFetched() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = lock.withLock { () -> Bool in
                if _fetched { return true }
                fetchedWaiters.append(cont)
                return false
            }
            if done { cont.resume() }
        }
    }

    private func handle(_ connection: NWConnection) {
        lock.withLock { clients[ObjectIdentifier(connection)] = connection }
        connection.start(queue: .global(qos: .userInitiated))
        // As Android: 10 s to send the request line.
        let asked = Once()
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
            if asked.claim() { self?.drop(connection) }
        }
        requestLine(connection, Data(), asked) { [self] first in
            var ok = first.hasPrefix("GET \(path) ") || first.hasPrefix("GET \(path)?")
            // v3 serves its body once, and only once the session armed it.
            var v3Key: Data?
            if ok, case .v3(let slot) = source {
                v3Key = slot.claim()
                ok = v3Key != nil
            }
            let header = "HTTP/1.1 \(ok ? "200 OK" : "404 Not Found")\r\nContent-Length: \(ok ? length : 0)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { [self] error in
                guard ok, error == nil else {
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                        self.drop(connection)
                    })
                    return
                }
                lock.withLock {
                    _requested = true
                    _sent = 0
                    latest = ObjectIdentifier(connection)
                }
                body(connection, v3Key: v3Key)
            })
        }
    }

    /// Reads until the request line is whole, over as many reads as it takes: a client may
    /// send it in more than one segment. Gives up past 8 KiB, at the end of the stream, or on
    /// an error, and the 10 s timer gives up on a client that sends no line at all.
    private func requestLine(_ connection: NWConnection, _ got: Data, _ asked: Once, _ then: @escaping (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] data, _, complete, error in
            var got = got
            if let data { got.append(data) }
            if let end = got.range(of: Data("\r\n".utf8)) {
                guard asked.claim() else { return }
                then(String(decoding: got[..<end.lowerBound].map { $0 }, as: Unicode.ASCII.self))
                return
            }
            guard error == nil, !complete, got.count < 8192 else {
                if asked.claim() { drop(connection) }
                return
            }
            requestLine(connection, got, asked, then)
        }
    }

    private func body(_ connection: NWConnection, v3Key: Data?) {
        switch source {
        case .v3(let slot):
            guard let key = v3Key, let sealed = try? V3Bulk.Streamed(files: slot.files, key: key) else {
                drop(connection)
                return
            }
            pump(connection, next: { _ in try sealed.next() }, close: {})
        case .data(let data):
            pump(connection, next: { offset in
                guard offset < data.count else { return nil }
                return data.subdata(in: offset..<min(offset + chunk, data.count))
            }, close: {})
        }
    }

    /// Writes the body a piece at a time, each after the last was taken by the network. A
    /// `next` that throws cuts the connection: the client holds a short body.
    private func pump(_ connection: NWConnection, next: @escaping (Int) throws -> Data?, close: @escaping () -> Void) {
        var offset = 0
        func step() {
            let piece: Data?
            do {
                piece = try next(offset)
            } catch {
                close()
                drop(connection)
                return
            }
            guard let piece else {
                close()
                finished(connection, wrote: UInt64(offset))
                return
            }
            connection.send(content: piece, completion: .contentProcessed { [self] error in
                if error != nil {
                    close()
                    drop(connection)
                    return
                }
                offset += piece.count
                lock.withLock {
                    if latest == ObjectIdentifier(connection) { _sent = UInt64(offset) }
                }
                step()
            })
        }
        step()
    }

    /// The v3 body's pieces for the offer's CoC (`SPEC.md` §8.6), or nil when this is
    /// no v3 server or the one serve is taken. Its progress shows as a GET's does.
    func cocPieces() -> (() throws -> Data?)? {
        guard case .v3(let slot) = source, let key = slot.claim(), let sealed = try? V3Bulk.Streamed(files: slot.files, key: key)
        else { return nil }
        lock.withLock {
            _requested = true
            _sent = 0
            latest = nil
        }
        var sent: UInt64 = 0
        return { [self] in
            let piece = try sealed.next()
            if let piece {
                sent += UInt64(piece.count)
                lock.withLock { if latest == nil { _sent = sent } }
            }
            return piece
        }
    }

    /// The body on the CoC ended; `whole` when all of it went out and the receiver closed.
    func cocEnded(whole: Bool) {
        guard whole else { return }
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            _fetched = true
            let waiters = fetchedWaiters
            fetchedWaiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume() }
    }

    /// Sent is not received. The client closing its side after the whole body is.
    /// Counted for this connection alone: a retry or a second client running beside it changes
    /// what `sent` shows, never whether this one took the whole body.
    private func finished(_ connection: NWConnection, wrote: UInt64) {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        // As Android: the client has 30 s to close, and only a clean close counts. A reset, or
        // bytes after the body, is not a delivery.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in self?.drop(connection) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [self] data, _, complete, error in
            let whole = wrote == length
            if whole && complete && error == nil && (data?.isEmpty ?? true) {
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    _fetched = true
                    let waiters = fetchedWaiters
                    fetchedWaiters.removeAll()
                    return waiters
                }
                waiters.forEach { $0.resume() }
            }
            drop(connection)
        }
    }

    private func drop(_ connection: NWConnection) {
        lock.withLock { _ = clients.removeValue(forKey: ObjectIdentifier(connection)) }
        connection.cancel()
    }
}

private let chunk = 256 * 1024

/// True for the first caller only.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

enum WifiAddress {
    /// This phone's address on a local network, or nil when it is on none. Mobile data does
    /// not count: `en0` is Wi-Fi, `en1`… are wired adapters, and `bridge100` is a hotspot.
    static func ipv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = ptr {
            defer { ptr = iface.pointee.ifa_next }
            // getifaddrs lists interfaces with no address at all.
            guard let sa = iface.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: iface.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var addr = sa.pointee
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(sa.pointee.sa_len)
            guard getnameinfo(&addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            // Site-local only, as Android: 10/8, 172.16/12, 192.168/16.
            let parts = ip.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 4 else { continue }
            if parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168) {
                return ip
            }
        }
        return nil
    }
}

/// Held files for a v3 offer, and the key that seals them once the session has made it.
final class V3Slot: @unchecked Sendable {
    let files: [HeldFile]
    private let lock = NSLock()
    private var key: Data?
    private var claimed = false

    init(files: [HeldFile]) { self.files = files }

    func arm(_ key: Data) {
        lock.withLock { self.key = key }
    }

    /// The key, to the first GET after `arm` only.
    func claim() -> Data? {
        lock.withLock {
            guard !claimed, let key else { return nil }
            claimed = true
            return key
        }
    }
}
