import Darwin
import Foundation

/// The receiver's listener on the local network (`SPEC.md` §4.1), as Linux and Windows have:
/// one TCP port on each private address of this device, a session per connection through
/// the same records as on a CoC. Who gets in is the Rust core's (`lan_gate`): a token from an
/// INFO read in the last minute lets in everything once; none lets in only paired messages.
///
/// A phone's or a Mac's Bluetooth link from a stock BlueZ can drop under a busy radio; a
/// paired sender that reached this device before comes straight here instead, with no
/// Bluetooth at all.
public final class V3LanListener: @unchecked Sendable {
    /// Serves one admitted connection: `near` when it showed a good token. Called on a
    /// thread of its own; return when the session is over.
    public typealias Serve = (_ channel: V3Channel, _ near: Bool, _ peer: String) -> Void

    private let serve: Serve
    private let lock = NSLock()
    private var sockets: [Int32] = []
    private var running = false
    private var nets: [V3LanNet] = []
    private var port: UInt16 = 0
    /// Sessions by the core's slot id, to close one the gate evicts.
    private var sessions: [UInt64: V3Channel] = [:]
    private var rescan: DispatchSourceTimer?
    private let portKey: String

    /// `portKey` names where the last port is kept (UserDefaults), so INFO a sender kept stays
    /// right after a restart.
    public init(portKey: String = "v3LanPort", serve: @escaping Serve) {
        self.portKey = portKey
        self.serve = serve
    }

    /// The port and addresses listened on, for the logs; nil while not listening.
    public var listening: (port: UInt16, addrs: [String])? {
        lock.lock()
        defer { lock.unlock() }
        return running && !sockets.isEmpty ? (port, nets.map(\.addr)) : nil
    }

    /// Listens on this device's private addresses, and follows them as they change. Calling
    /// it again while running does nothing.
    public func start() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        bind()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let was = self.nets
            let up = self.running
            self.lock.unlock()
            if up && V3LanNet.current() != was {
                fputs("bledrop: v3 tcp: addresses changed; listening again\n", stderr)
                self.unbind()
                self.bind()
            }
        }
        lock.lock()
        rescan = timer
        lock.unlock()
        timer.resume()
    }

    /// Stops listening: INFO drops LAN. Sessions under way finish.
    public func stop() {
        lock.lock()
        running = false
        rescan?.cancel()
        rescan = nil
        lock.unlock()
        unbind()
    }

    private func unbind() {
        lock.lock()
        let open = sockets
        sockets = []
        nets = []
        lock.unlock()
        _ = try? Core.ask(["op": "v3_lan_stopped"])
        for fd in open {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func bind() {
        let found = V3LanNet.current()
        var want = UInt16(UserDefaults.standard.integer(forKey: portKey))
        var bound: [(Int32, V3LanNet)] = []
        for net in found {
            // One port on every address: the first bind picks it, the rest follow it.
            var fd = Self.listen(net, port: want)
            if fd < 0 && bound.isEmpty && want != 0 {
                fd = Self.listen(net, port: 0)
            }
            guard fd >= 0 else {
                fputs("bledrop: v3 tcp: cannot listen on \(net.addr):\(want): errno \(errno)\n", stderr)
                continue
            }
            if bound.isEmpty { want = Self.port(of: fd) }
            bound.append((fd, net))
        }
        lock.lock()
        guard running else {
            lock.unlock()
            bound.forEach { Darwin.close($0.0) }
            return
        }
        sockets = bound.map(\.0)
        nets = bound.map(\.1)
        port = want
        lock.unlock()
        if bound.isEmpty {
            fputs("bledrop: v3 tcp: no private address to listen on; Bluetooth only\n", stderr)
            return
        }
        UserDefaults.standard.set(Int(want), forKey: portKey)
        let list = bound.map { ["addr": $0.1.addr, "prefix": $0.1.prefix] as [String: Any] }
        _ = try? Core.ask(["op": "v3_lan_listening", "port": Int(want), "nets": list])
        fputs("bledrop: v3 tcp listening on port \(want) at \(bound.map(\.1.addr).joined(separator: ", "))\n", stderr)
        for (fd, _) in bound {
            Thread { [weak self] in self?.accept(fd) }.start()
        }
    }

    private func accept(_ listener: Int32) {
        while true {
            var addr = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listener, $0, &len) }
            }
            if fd < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return  // closed by unbind()
            }
            let source = V3LanNet.text(of: &addr)
            Thread { [weak self] in
                guard let self else {
                    Darwin.close(fd)
                    return
                }
                self.handle(fd, source: source)
            }.start()
        }
    }

    private func handle(_ fd: Int32, source: String) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        guard let arrived = try? Core.ask(["op": "v3_lan_arrive", "source": source]),
              let ticket = arrived["ticket"] as? NSNumber
        else {
            fputs("bledrop: v3 tcp: refused \(source): not on a local subnet, or too many owe a preamble\n", stderr)
            Darwin.close(fd)
            return
        }
        guard let preamble = Self.readPreamble(fd) else {
            _ = try? Core.ask(["op": "v3_lan_gone", "ticket": ticket])
            Darwin.close(fd)
            return
        }
        guard let admitted = try? Core.ask(["op": "v3_lan_admit", "ticket": ticket, "preamble": preamble.hex]),
              let slot = (admitted["slot"] as? NSNumber)?.uint64Value
        else {
            fputs("bledrop: v3 tcp from \(source): no slot, or no preamble\n", stderr)
            Darwin.close(fd)
            return
        }
        let near = admitted["near"] as? Bool ?? false
        guard let channel = V3Channel(socket: fd, carrier: "lan \(source)") else {
            _ = try? Core.ask(["op": "v3_lan_free", "slot": NSNumber(value: slot)])
            Darwin.close(fd)
            return
        }
        lock.lock()
        if let evict = (admitted["evict"] as? NSNumber)?.uint64Value, let old = sessions.removeValue(forKey: evict) {
            fputs("bledrop: v3 tcp: closing a session without a token for a sender with one\n", stderr)
            old.close()
        }
        sessions[slot] = channel
        lock.unlock()
        fputs("bledrop: v3 tcp from \(source) (\(near ? "token" : "no token: paired only"))\n", stderr)
        serve(channel, near, source)
        lock.lock()
        sessions.removeValue(forKey: slot)
        lock.unlock()
        _ = try? Core.ask(["op": "v3_lan_free", "slot": NSNumber(value: slot)])
    }

    /// The 12-byte preamble within 2 s (`lan_gate::PREAMBLE_WAIT`), or nil.
    private static func readPreamble(_ fd: Int32) -> Data? {
        var wait = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        let want = 12
        var buf = [UInt8](repeating: 0, count: want)
        var got = 0
        let deadline = Date().addingTimeInterval(2)
        while got < want, Date() < deadline {
            let from = got
            let n = buf.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress! + from, want - from, 0) }
            if n <= 0 { return nil }
            got += n
        }
        var none = timeval(tv_sec: 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        return got == want ? Data(buf) : nil
    }

    private static func listen(_ net: V3LanNet, port: UInt16) -> Int32 {
        let fd = Darwin.socket(net.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return -1 }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if net.family == AF_INET6 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        var ok = net.withSockaddr(port: port) { Darwin.bind(fd, $0, $1) } == 0
        ok = ok && Darwin.listen(fd, 16) == 0
        if !ok {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private static func port(of fd: Int32) -> UInt16 {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return withUnsafePointer(to: &addr) { p -> UInt16 in
            if Int32(p.pointee.ss_family) == AF_INET6 {
                return p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
            }
            return p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
        }
    }
}

/// One private address of this device and its prefix length.
public struct V3LanNet: Equatable, Sendable {
    public let addr: String
    public let prefix: Int
    let family: Int32
    /// IPv6 scope, for a link-local address; 0 otherwise.
    let scope: UInt32

    /// This device's private addresses, Wi-Fi and Ethernet first, at most four (INFO holds
    /// four). Tunnels, AirDrop's AWDL, bridges and loopback are left out: a sender would only
    /// time out on them, and only private ones are kept (the core's rule).
    public static func current() -> [V3LanNet] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [(Int, V3LanNet)] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            let name = String(cString: i.ifa_name)
            let flags = Int32(i.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let a = i.ifa_addr, let m = i.ifa_netmask else { continue }
            if ["utun", "awdl", "llw", "bridge", "ipsec", "ap", "gif", "stf", "anpi", "lo"].contains(where: name.hasPrefix) { continue }
            let family = Int32(a.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            var text = String(cString: host)
            var scope: UInt32 = 0
            if let pct = text.firstIndex(of: "%") {
                text = String(text[..<pct])
                scope = a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_scope_id }
            }
            // Link-local IPv6 needs a scope a sender cannot know: left out.
            if family == AF_INET6 && text.lowercased().hasPrefix("fe80") { continue }
            let prefix = maskBits(m, family)
            let rank = name.hasPrefix("en") ? 0 : 1
            out.append((rank, V3LanNet(addr: text, prefix: prefix, family: family, scope: scope)))
        }
        // Private IPv4 and unique-local IPv6 only, by the core's own rule: a global IPv6
        // address is reachable from the internet, and nothing listens there (§4.1).
        let allowed = Set((try? Core.ask(["op": "v3_lan_private", "addrs": out.map(\.1.addr)]))?["addrs"] as? [String] ?? [])
        let sorted = out.filter { allowed.contains($0.1.addr) }.sorted { ($0.0, $0.1.family == AF_INET6 ? 1 : 0) < ($1.0, $1.1.family == AF_INET6 ? 1 : 0) }
        var seen = Set<String>()
        return sorted.map(\.1).filter { seen.insert($0.addr).inserted }.prefix(4).map { $0 }
    }

    private static func maskBits(_ m: UnsafeMutablePointer<sockaddr>, _ family: Int32) -> Int {
        if family == AF_INET {
            return m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.nonzeroBitCount }
        }
        return m.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p -> Int in
            withUnsafeBytes(of: p.pointee.sin6_addr) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
        }
    }

    func withSockaddr<T>(port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        if family == AF_INET {
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = port.bigEndian
            inet_pton(AF_INET, addr, &sa.sin_addr)
            return withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        }
        var sa = sockaddr_in6()
        sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sa.sin6_family = sa_family_t(AF_INET6)
        sa.sin6_port = port.bigEndian
        sa.sin6_scope_id = scope
        inet_pton(AF_INET6, addr, &sa.sin6_addr)
        return withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
    }

    /// A peer's address as text, without an IPv6 scope.
    static func text(of addr: inout sockaddr_storage) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len = socklen_t(addr.ss_len)
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) }
        }
        let text = String(cString: host)
        let bare = text.split(separator: "%").first.map(String.init) ?? text
        // An IPv4 sender on a dual-stack socket would show as ::ffff:a.b.c.d; these sockets
        // are v6-only, but strip it anyway.
        return bare.hasPrefix("::ffff:") ? String(bare.dropFirst(7)) : bare
    }
}
