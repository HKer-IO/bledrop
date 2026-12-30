import Foundation

/// Auto-decline (`SPEC.md` §5.4): a peer whose pairing requests the user declined
/// three times in ten minutes is declined with no code shown, as AirDrop does. A peer is its
/// Bluetooth identity and its `from`, since neither is authenticated.
public final class V3Declines: @unchecked Sendable {
    public static let limit = 3
    public static let window: TimeInterval = 600
    private var seen: [String: [Date]] = [:]
    private let lock = NSLock()

    public init() {}

    private static func key(_ peer: String, _ from: String) -> String { peer + "\u{0}" + from }

    public func record(_ peer: String, _ from: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        // Old entries go, so strangers cannot grow the map without end.
        seen = seen.compactMapValues { times in
            let kept = times.filter { now.timeIntervalSince($0) < Self.window }
            return kept.isEmpty ? nil : kept
        }
        seen[Self.key(peer, from), default: []].append(now)
    }

    public func blocked(_ peer: String, _ from: String, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (seen[Self.key(peer, from)] ?? []).filter { now.timeIntervalSince($0) < Self.window }.count >= Self.limit
    }

    public var peers: Int {
        lock.lock()
        defer { lock.unlock() }
        return seen.count
    }
}
