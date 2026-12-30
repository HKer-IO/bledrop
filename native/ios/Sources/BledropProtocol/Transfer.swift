import Foundation

public enum BulkUrlDecision: String, Equatable {
    case reject
    case localConfirm = "local_confirm"
}

/// Where an offer's body can be fetched: `"http"` with its URL, or `"l2cap"`, the offer's CoC.
public struct TransferLocation: Equatable {
    public var via: String
    public var url: String?

    public init(via: String, url: String? = nil) {
        self.via = via
        self.url = url
    }
}

/// Item entry when `kind` is `"files"`. `sha256` is nil when the sender left it out (SPEC.md §8.1).
public struct TransferItem: Equatable {
    public var name: String
    public var size: UInt64
    public var sha256: Data?

    public init(name: String, size: UInt64, sha256: Data?) {
        self.name = name
        self.size = size
        self.sha256 = sha256
    }
}

/// A v3 files offer as the prompts show it (`SPEC.md` §8). Nothing is fetched before Accept:
/// `acceptV3Files` fetches `v3`'s body.
public struct TransferOffer: Equatable {
    public var message: Message
    /// The paired sender's device id; empty when the offer came ANON.
    public var senderId: Data
    public var at: [TransferLocation]
    public var items: [TransferItem]
    public var v3: V3FilesOffer
}

func transferOfferSummary(items: [TransferItem], at: [TransferLocation], total: UInt64) -> String {
    let locs = at.map { loc in
        loc.via + (loc.via == "http" ? " \(loc.url ?? "")" : "")
    }.joined(separator: ", ")
    let names = items.map { "\($0.name) (\($0.size))" }.joined(separator: ", ")
    return "files transfer [\(names)] (\(total) bytes) via \(locs)"
}

// MARK: - §7 address policy

/// Only an address literal on the local network is fetched from. A host name is refused
/// unresolved: a name would let anyone in radio range point the receiver at any server.
public func classifyBulkHTTPURL(_ url: String) -> BulkUrlDecision {
    guard isURL(url) else { return .reject }
    let rest: Substring
    if url.hasPrefix("https://") {
        rest = url.dropFirst(8)
    } else if url.hasPrefix("http://") {
        rest = url.dropFirst(7)
    } else {
        return .reject
    }
    let authority = rest.prefix { !"/?#".contains($0) }
    guard !authority.isEmpty, !authority.contains("@") else { return .reject }

    let host: String
    if authority.hasPrefix("["), let end = authority.firstIndex(of: "]") {
        host = String(authority[authority.index(after: authority.startIndex)..<end])
    } else if authority.filter({ $0 == ":" }).count == 1, let i = authority.lastIndex(of: ":") {
        host = String(authority[..<i])
    } else {
        host = String(authority)
    }
    guard !host.isEmpty else { return .reject }

    return classifyIPLiteral(host) ?? .reject
}

private func isTextualIP(_ host: String) -> Bool {
    if host.contains(":") { return true }
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    return labels.count == 4 && labels.allSatisfy { UInt8($0) != nil }
}

private func ipv4Parts(_ host: String) -> [Int]? {
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count == 4 else { return nil }
    var parts: [Int] = []
    for label in labels {
        guard let n = UInt8(label) else { return nil }
        parts.append(Int(n))
    }
    return parts
}

/// Loopback / unspecified / multicast / cloud metadata (and IPv4-mapped forms).
private func isRefusedIP(_ host: String) -> Bool {
    let h = host.lowercased()
    if h == "::1" || h == "fd00:ec2::254" || h == "::ffff:169.254.169.254" { return true }
    if let parts = ipv4Parts(h) {
        let a = parts[0], b = parts[1]
        if a == 127 || a == 0 { return true }
        if a == 169 && b == 254 && parts[2] == 169 && parts[3] == 254 { return true }
        if (224...239).contains(a) { return true }
        return false
    }
    return false
}

/// Returns a decision for IP literals; nil if `host` is not an IP literal.
private func classifyIPLiteral(_ host: String) -> BulkUrlDecision? {
    guard isTextualIP(host) else { return nil }
    if isRefusedIP(host) { return .reject }
    if let parts = ipv4Parts(host) {
        let a = parts[0], b = parts[1]
        if a == 10 { return .localConfirm }
        if a == 172 && (16...31).contains(b) { return .localConfirm }
        if a == 192 && b == 168 { return .localConfirm }
        if a == 169 && b == 254 { return .localConfirm }
        if a == 100 && (64...127).contains(b) { return .localConfirm }
        return .reject  // public IPv4 literal
    }
    let h = host.lowercased()
    if h.hasPrefix("fe80:") { return .localConfirm }
    return .reject
}
