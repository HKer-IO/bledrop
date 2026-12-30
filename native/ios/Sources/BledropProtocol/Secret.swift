import Foundation

/// A secret as a prompt shows it. `senderId` is the paired sender's device id, empty when the
/// sender is not paired (`SPEC.md` §7).
public struct SecretDecrypt: Equatable {
    public var message: Message
    public var senderId: Data

    public init(message: Message, senderId: Data) {
        self.message = message
        self.senderId = senderId
    }
}

/// The text rules a secret meets before it goes out.
public func checkSecretFields(from: String, secret: String) throws {
    if from.unicodeScalars.contains(where: forbiddenInFrom) { throw ProtocolError.forbiddenCharacter }
    if secret.unicodeScalars.contains(where: forbiddenInText) { throw ProtocolError.forbiddenCharacter }
    guard (1...maxPayloadScalars).contains(secret.unicodeScalars.count) else { throw ProtocolError.badLength }
}
