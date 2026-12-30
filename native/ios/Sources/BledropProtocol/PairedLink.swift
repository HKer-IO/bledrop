import CryptoKit
import Foundation

/// A `url` from a PAIRED sender (`SPEC.md` §7.2): the session authenticated it, so its prompt
/// may say trusted and open it under the trusted-sender allowlist. An ANON link is plain text.
public struct PairedLink: Equatable {
    public var message: Message
    /// The pair's device id.
    public var senderId: Data

    public init(message: Message, senderId: Data) {
        self.message = message
        self.senderId = senderId
    }
}

// MARK: - The trusted-sender Open allowlist (SPEC §7.2)

/// Why a link passes only the trusted-sender Open allowlist, for the lines a prompt shows.
public struct Reach: Equatable, Sendable {
    /// The link is `http://`: the page is not encrypted on its way.
    public var plainHTTP: Bool
    /// The host is on the local network: a private, link-local, shared or unique-local
    /// address, a single-label name, or a `.local` name.
    public var local: Bool

    public init(plainHTTP: Bool, local: Bool) {
        self.plainHTTP = plainHTTP
        self.local = local
    }
}

/// Whether a link from a sender whose key is pinned may be opened, and why it differs from an
/// ordinary `https://` link. Nil when it may not be opened at all.
public func trustedOpen(_ s: String) -> Reach? {
    guard isURL(s), let authority = urlAuthority(s), authority.unicodeScalars.count <= 64 else { return nil }
    var host = hostFromAuthority(authority).lowercased()
    // A browser decodes a percent-encoded host, and drops one trailing dot.
    if host.contains("%") { return nil }
    if host.hasSuffix(".") { host.removeLast() }
    if host.isEmpty { return nil }
    let plainHTTP = s.hasPrefix("http://")
    let local: Bool
    if authority.hasPrefix("[") {
        guard let v6 = parseIPv6(host), let reach = v6Reach(v6) else { return nil }
        local = reach
    } else if host.contains(":") || authority.filter({ $0 == ":" }).count > 1 {
        return nil
    } else if numericLabel(host.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? host) {
        // A browser reads a host whose last label is a number as an IPv4 address, in forms
        // (`2130706433`, `0x7f.1`, `010.0.0.1`) that would slip past the checks below. Only
        // the plain dotted quad is taken.
        guard let v4 = strictDottedQuad(host), let reach = v4Reach(v4) else { return nil }
        local = reach
    } else {
        if host == "localhost" || host.hasSuffix(".localhost") { return nil }
        local = !host.contains(".") || host.hasSuffix(".local")
    }
    return Reach(plainHTTP: plainHTTP, local: local)
}

func hostFromAuthority(_ authority: String) -> String {
    if authority.hasPrefix("[") {
        let rest = authority.dropFirst()
        guard let end = rest.firstIndex(of: "]") else { return authority }
        return String(rest[..<end])
    }
    let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
    if parts.count == 2 { return String(parts[0]) }
    return String(parts.first ?? Substring(authority))
}

func numericLabel(_ label: String) -> Bool {
    if label.hasPrefix("0x") || label.hasPrefix("0X") {
        return label.dropFirst(2).allSatisfy(\.isHexDigit)
    }
    return !label.isEmpty && label.utf8.allSatisfy { (0x30...0x39).contains($0) }
}

private func strictDottedQuad(_ host: String) -> [UInt8]? {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var octets: [UInt8] = []
    for p in parts {
        guard !p.isEmpty, p.count <= 3, p.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              !(p.count > 1 && p.hasPrefix("0")), let o = UInt8(p)
        else { return nil }
        octets.append(o)
    }
    return octets
}

private func parseIPv6(_ host: String) -> [UInt8]? {
    var addr = in6_addr()
    guard inet_pton(AF_INET6, host, &addr) == 1 else { return nil }
    return withUnsafeBytes(of: &addr) { Array($0) }
}

/// `local` for an address a trusted link may name, nil for one it may not.
private func v6Reach(_ b: [UInt8]) -> Bool? {
    // IPv4-mapped, ::ffff:a.b.c.d.
    if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {
        return v4Reach(Array(b[12..<16]))
    }
    let loopback = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
    let unspecified = b.allSatisfy { $0 == 0 }
    if loopback || unspecified || b[0] == 0xff { return nil }
    // fd00:ec2::254, a cloud metadata address.
    if b == [0xfd, 0x00, 0x0e, 0xc2] + [UInt8](repeating: 0, count: 10) + [0x02, 0x54] { return nil }
    let uniqueLocal = b[0] & 0xfe == 0xfc
    let linkLocal = b[0] == 0xfe && b[1] & 0xc0 == 0x80
    return uniqueLocal || linkLocal
}

private func v4Reach(_ o: [UInt8]) -> Bool? {
    // Loopback, this network (0.0.0.0/8), multicast, limited broadcast.
    if o[0] == 127 || o[0] == 0 || (224...239).contains(o[0]) || o == [255, 255, 255, 255] { return nil }
    // 169.254.169.254, a cloud metadata address.
    if o == [169, 254, 169, 254] { return nil }
    let privateNet = o[0] == 10 || (o[0] == 172 && o[1] & 0xf0 == 16) || (o[0] == 192 && o[1] == 168)
    let linkLocal = o[0] == 169 && o[1] == 254
    let shared = o[0] == 100 && o[1] & 0xc0 == 64
    return privateNet || linkLocal || shared
}
