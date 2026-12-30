import BledropProtocol
import Foundation
import Network

/// Files to be sealed as they are fetched (`SPEC.md` §8.3), held open from the offer
/// on: the offer carries only their names and sizes. `close` lets go of them; a fetch still
/// running then ends short.
final class HeldFiles {
    let files: [OpenFile]
    let items: [TransferItem]

    var plain: UInt64 { items.reduce(0) { $0 + $1.size } }

    /// Opens every file. Throws when one cannot be opened as a plain file, as sealing would.
    init(_ urls: [URL]) throws {
        var files: [OpenFile] = []
        do {
            for url in urls {
                _ = try sendableName(url)
                files.append(try OpenFile(url))
            }
        } catch {
            files.forEach { $0.close() }
            throw error
        }
        self.files = files
        items = try zip(urls, files).map { TransferItem(name: try sendableName($0), size: $1.size, sha256: nil) }
        guard plain > 0, plain <= V3Bulk.maxPlaintext else {
            close()
            throw plain == 0 ? SendError.emptyFiles : ProtocolError.tooLarge
        }
    }

    func close() {
        files.forEach { $0.close() }
    }
}

/// A file's name as an item carries it: one plain path component.
func sendableName(_ url: URL) throws -> String {
    let name = url.lastPathComponent
    guard !name.isEmpty, name != ".", name != "..",
          !name.contains("/"), !name.contains("\\"), !name.contains("\0")
    else { throw ProtocolError.forbiddenCharacter }
    return name
}

/// Ephemeral HTTP/1.1 server that answers GET ``path`` with a v3 body of `length` bytes,
/// sealed from held files a piece at a time as it goes out (`SPEC.md` §8.4). A body
/// that throws cuts the GET short, and it does not count as served.
final class BulkHTTPServer: @unchecked Sendable {
    /// No GET has the body yet, one is being sent it, or one got all of it.
    enum Fetch { case waiting, sending, served }

    /// The held files of a v3 offer, and the key MSG made for them. The first GET once the
    /// key is in claims the body; no later one gets it, so a file that changed is never
    /// sealed twice under one key and nonce.
    final class V3Slot: @unchecked Sendable {
        let held: HeldFiles
        private let lock = NSLock()
        private var key: Data?
        private var claimed = false

        init(_ held: HeldFiles) { self.held = held }

        func arm(_ key: Data) {
            lock.lock()
            self.key = key
            lock.unlock()
        }

        func claim() -> Data? {
            lock.lock()
            defer { lock.unlock() }
            guard let key, !claimed else { return nil }
            claimed = true
            return key
        }
    }

    /// One GET's body: the next piece, or nil at its end.
    private typealias Pieces = () throws -> Data?

    private let slot: V3Slot
    let length: UInt64
    /// Unguessable, and told only to the receiver the offer went to: any device on the network
    /// can reach the port, and a GET by one of them must not count as the receiver's.
    let path: String
    private let queue = DispatchQueue(label: "org.bledrop.bulk")
    private var listener: NWListener?
    private let lock = NSLock()
    private var sending = 0
    private var served = false
    private var stopped = false
    private var began = false
    private var movedAt = ContinuousClock.now
    private var open: [ObjectIdentifier: NWConnection] = [:]

    /// Serves held files as a v3 body: nothing until `slot` is armed, and then once.
    init(v3 slot: V3Slot) {
        self.slot = slot
        length = V3Bulk.bodyLength(slot.held.plain)
        path = "/v3/" + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// The body for the one GET, or nil when none can be made: not armed, or claimed already.
    private func pieces() -> (next: Pieces, close: () -> Void)? {
        guard let key = slot.claim(), let body = try? V3Bulk.Streamed(files: slot.held.files, key: key) else { return nil }
        return ({ try body.next() }, {})
    }

    var port: NWEndpoint.Port { listener?.port ?? 0 }

    var fetch: Fetch {
        lock.lock()
        defer { lock.unlock() }
        return served ? .served : sending > 0 ? .sending : .waiting
    }

    /// A GET for the body began, whether or not it finished.
    var fetchBegan: Bool {
        lock.lock()
        defer { lock.unlock() }
        return began
    }

    /// How long since a piece last went out, or a GET began or ended. Any download moving
    /// counts: a receiver that retries is not cut off for a first attempt left hanging.
    var stillFor: Duration {
        lock.lock()
        defer { lock.unlock() }
        return ContinuousClock.now - movedAt
    }

    /// Ready to serve, or throws. A listener that cannot start (the network went away, or it
    /// was cancelled) fails here rather than leaving the caller waiting.
    func start() async throws {
        try Task.checkCancellation()
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] in self?.handle($0) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        cont.resume()
                    case .failed(let error), .waiting(let error):
                        // Cancelled here, so it can never turn ready later and serve on its own.
                        listener.cancel()
                        cont.resume(throwing: error)
                    case .cancelled:
                        cont.resume(throwing: CancellationError())
                    default:
                        return
                    }
                    listener.stateUpdateHandler = nil
                }
                listener.start(queue: queue)
            }
        } onCancel: {
            listener.cancel()
        }
    }

    /// Stops listening and cuts off a GET still being sent, at once: a send the network is not
    /// taking would otherwise never reach the next piece, where `stopped` is checked.
    func stop() {
        lock.lock()
        stopped = true
        let cut = Array(open.values)
        lock.unlock()
        listener?.cancel()
        listener = nil
        for connection in cut { connection.cancel() }
    }

    private func handle(_ connection: NWConnection) {
        // Every connection, so stop() cuts them all, a GET still to come included.
        lock.lock()
        if stopped {
            lock.unlock()
            return connection.cancel()
        }
        open[ObjectIdentifier(connection)] = connection
        lock.unlock()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                guard let self else { return }
                self.lock.lock()
                self.open[ObjectIdentifier(connection)] = nil
                self.lock.unlock()
            default:
                break
            }
        }
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, _, error in
            guard error == nil, let data, let req = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let first = req.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            guard first.hasPrefix("GET \(path) ") || first.hasPrefix("GET \(path)?"),
                  let file = pieces()
            else {
                let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            lock.lock()
            if stopped {
                lock.unlock()
                file.close()
                connection.cancel()
                return
            }
            sending += 1
            began = true
            movedAt = .now
            lock.unlock()
            let head = "HTTP/1.1 200 OK\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { [self] error in
                if error != nil { return finish(file, connection, served: false) }
                stream(file, from: 0, on: connection)
            })
        }
    }

    /// The v3 body's pieces for the offer's CoC (`SPEC.md` §8.6), counted as a
    /// fetch the way a GET is: nil when the one serve is already taken.
    func cocPieces() -> (() throws -> Data?)? {
        guard let file = pieces() else { return nil }
        lock.lock()
        if stopped {
            lock.unlock()
            file.close()
            return nil
        }
        sending += 1
        began = true
        movedAt = .now
        lock.unlock()
        return { [self] in
            let piece = try file.next()
            lock.lock()
            movedAt = .now
            lock.unlock()
            return piece
        }
    }

    /// The body on the CoC ended; `whole` when all of it went out.
    func cocEnded(whole: Bool) {
        lock.lock()
        sending -= 1
        movedAt = .now
        if whole { served = true }
        lock.unlock()
    }

    /// Sends the next piece once the network has taken the one before.
    private func stream(_ file: (next: Pieces, close: () -> Void), from sent: UInt64, on connection: NWConnection) {
        lock.lock()
        let stop = stopped
        movedAt = .now
        lock.unlock()
        if stop { return finish(file, connection, served: false) }
        if sent == length { return finish(file, connection, served: true) }
        guard let piece = try? file.next(), !piece.isEmpty, sent + UInt64(piece.count) <= length else {
            return finish(file, connection, served: false)
        }
        connection.send(content: piece, completion: .contentProcessed { [self] error in
            if error != nil { return finish(file, connection, served: false) }
            stream(file, from: sent + UInt64(piece.count), on: connection)
        })
    }

    private func finish(_ file: (next: Pieces, close: () -> Void), _ connection: NWConnection, served whole: Bool) {
        file.close()
        connection.cancel()
        lock.lock()
        sending -= 1
        // The end of a download is news too: a break is reported from here, not from the
        // accept window's end.
        movedAt = .now
        if whole { served = true }
        lock.unlock()
    }
}

enum WifiAddress {
    /// Primary Wi‑Fi IPv4 (`en0`), if any.
    static func ipv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = ptr {
            defer { ptr = iface.pointee.ifa_next }
            guard iface.pointee.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: iface.pointee.ifa_name)
            guard name == "en0" else { continue }
            var addr = iface.pointee.ifa_addr.pointee
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(iface.pointee.ifa_addr.pointee.sa_len)
            guard getnameinfo(&addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            return String(cString: host)
        }
        return nil
    }
}
