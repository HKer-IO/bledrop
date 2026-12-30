import Foundation

/// One connected receiver, as the sender's BLE stack exposes it.
public protocol GattLink {
    func read(_ characteristic: UUID) async throws -> Data
    /// One ATT Write Request. Returns after the write response arrives.
    func write(_ characteristic: UUID, _ value: Data) async throws
    }

/// The receiver a send reached: its name, and the short id shown beside it.
public struct ReceiverInfo: Equatable {
    public let name: String
    public let fingerprint: String

    public init(name: String, fingerprint: String) {
        self.name = name
        self.fingerprint = fingerprint
    }
}

/// What a receiver is known by: its name. Its v3 identity is its device id (`V3Pairs`).
public struct Identity {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

/// One decrypted delivery with its TOFU metadata bound to the same value.
/// Apps must not read "latest secret/transfer" globals across a prompt queue.
public enum Incoming: Equatable {
    case classical(Message)
    case secret(SecretDecrypt)
    case transfer(TransferOffer)
    /// A `"url"` signed by its sender (`SPEC.md` §7.2). It never creates or replaces a pin.
    case link(PairedLink)

    public var message: Message {
        switch self {
        case .classical(let m): return m
        case .secret(let s): return s.message
        case .transfer(let t): return t.message
        case .link(let l): return l.message
        }
    }
}

public func truncatedName(_ name: String) -> Data {
    let b = Array(name.utf8)
    guard b.count > nameMax else { return Data(b) }
    var n = nameMax
    while n > 0, (b[n] & 0xC0) == 0x80 { n -= 1 }
    return Data(b[..<n])
}

public func advertisedNameFor(_ name: String) -> String {
    let ascii = String(String.UnicodeScalarView(name.unicodeScalars.filter(\.isASCII).prefix(advertisedNameMax)))
    return ascii.isEmpty ? "bledrop" : ascii
}
