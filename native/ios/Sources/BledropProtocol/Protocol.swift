import CryptoKit
import Foundation

public enum GATT {
    public static let service = UUID(uuidString: "b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01")!
    public static let name = UUID(uuidString: "b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01")!
}

public let maxPayloadScalars = 2000

let publicKeyLength = 65
/// The most Unicode scalars a PC name may carry on the wire.
public let nameMax = 20
let advertisedNameMax = 8
let envelopeOverhead = 1 + publicKeyLength + 12 + 16
let envelopeMax = 4096
let fromDisplayMax = 40

public enum ProtocolError: Error, Equatable {
    case forbiddenCharacter
    case badLength
    case notURL
    case tooLarge
    case invalidEnvelope
    /// The text rules do not take a secret or a transfer: a secret has its own
    /// (`checkSecretFields`), and files go as an offer.
    case secretNotImplemented
}

public enum Payload: Equatable {
    case text(String)
    case url(String)
    case secret(String)
    /// Setup summary for `"transfer"` (bulk arrives only after Accept).
    case transfer(String)

    public var type: String {
        switch self {
        case .text: return "text"
        case .url: return "url"
        case .secret: return "secret"
        case .transfer: return "transfer"
        }
    }

    public var body: String {
        switch self {
        case .text(let body), .url(let body), .secret(let body), .transfer(let body): return body
        }
    }
}

public struct Message: Equatable {
    public var from: String
    public var payload: Payload

    public init(from: String, payload: Payload) {
        self.from = from
        self.payload = payload
    }
}

public func fingerprint(_ publicKey: Data) -> String {
    SHA256.hash(data: publicKey).prefix(4).map { String(format: "%02x", $0) }.joined()
}

private let urlForbidden = Set(#""<>\^`{|}"#.utf8)

public func isURL(_ s: String) -> Bool {
    let b = Array(s.utf8)
    let rest: ArraySlice<UInt8>
    if b.starts(with: "https://".utf8) {
        rest = b.dropFirst(8)
    } else if b.starts(with: "http://".utf8) {
        rest = b.dropFirst(7)
    } else {
        return false
    }
    guard b.allSatisfy({ $0 > 0x20 && $0 < 0x7f && !urlForbidden.contains($0) }) else { return false }
    let authority = rest.prefix { !"/?#".utf8.contains($0) }
    return !authority.isEmpty && !authority.contains(UInt8(ascii: "@"))
}

public func urlAuthority(_ url: String) -> String? {
    guard isURL(url) else { return nil }
    let rest: Substring
    if url.hasPrefix("https://") {
        rest = url.dropFirst(8)
    } else if url.hasPrefix("http://") {
        rest = url.dropFirst(7)
    } else {
        return nil
    }
    let authority = rest.prefix { !"/?#".contains($0) }
    return authority.isEmpty ? nil : String(authority)
}

/// SPEC Open allowlist: https public DNS name (not IP / localhost / private).
public func isOpenableURL(_ s: String) -> Bool {
    guard isURL(s), s.hasPrefix("https://"), let authority = urlAuthority(s), authority.count <= 64 else {
        return false
    }
    var host: String
    if authority.hasPrefix("["), let end = authority.firstIndex(of: "]") {
        host = String(authority[authority.index(after: authority.startIndex)..<end]).lowercased()
    } else if authority.filter({ $0 == ":" }).count == 1, let i = authority.lastIndex(of: ":") {
        host = String(authority[..<i]).lowercased()
    } else {
        host = authority.lowercased()
    }
    if host.isEmpty || host.contains(":") { return false }
    if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") { return false }
    // A browser reads `127.1`, `0x7f.1` and `127.0.0.1.` as loopback, and decodes a
    // percent-encoded host: only a plain public DNS name opens for any sender.
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    if host.contains("%") || labels.contains(where: { $0.isEmpty }) { return false }
    if let last = labels.last, numericLabel(String(last)) { return false }
    return host.contains(".")
}

private let trimScalars = Set("\t\n\u{0B}\u{0C}\r ".unicodeScalars)

public func payload(for input: String) -> Payload {
    let scalars = input.unicodeScalars
    guard let start = scalars.firstIndex(where: { !trimScalars.contains($0) }),
          let end = scalars.lastIndex(where: { !trimScalars.contains($0) })
    else { return .text(input) }
    let url = String(scalars[start...end])
    return isURL(url) ? .url(url) : .text(input)
}

/// Characters a sender or receiver name must not carry: controls, bidi marks, line breaks.
public func forbiddenInFrom(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0...0x1f, 0x7f...0x9f, 0x61c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069: return true
    default: return false
    }
}

func forbiddenInText(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f...0x9f: return true
    default: return false
    }
}

// Swift strings hold only Unicode scalars, so the SPEC 5.3 surrogate rule needs no check here.
func check(_ message: Message) throws {
    // Classical 0x01 path: `"secret"` / `"transfer"` MUST use 0x02 helpers.
    if case .secret = message.payload { throw ProtocolError.secretNotImplemented }
    if case .transfer = message.payload { throw ProtocolError.secretNotImplemented }
    let body = message.payload.body
    if message.from.unicodeScalars.contains(where: forbiddenInFrom) {
        throw ProtocolError.forbiddenCharacter
    }
    switch message.payload {
    case .text:
        if body.unicodeScalars.contains(where: forbiddenInText) { throw ProtocolError.forbiddenCharacter }
    case .url:
        if !isURL(body) { throw ProtocolError.notURL }
    case .secret, .transfer:
        throw ProtocolError.secretNotImplemented
    }
    guard (1...maxPayloadScalars).contains(body.unicodeScalars.count) else { throw ProtocolError.badLength }
}

/// Throws exactly what `encrypt` would throw for `message`, without a key and without sealing.
/// A share sheet asks this before it touches the radio.
public func checkSealable(_ message: Message) throws {
    _ = try sealable(message)
}

/// The plaintext `encrypt` seals for `message`. Throws for a message `encrypt` refuses.
func sealable(_ message: Message) throws -> Data {
    try check(message)
    let plain = plaintext(message)
    guard plain.count + envelopeOverhead <= envelopeMax else { throw ProtocolError.tooLarge }
    return plain
}
