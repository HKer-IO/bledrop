import Foundation
import UIKit
import BledropProtocol

/// The phone's name as a receiver.
enum ReceiverIdentity {
    static func loadOrCreate() throws -> Identity {
        Identity(name: shortName(UIDevice.current.name))
    }

    static func shortName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "iPhone" }
        if trimmed.count <= 8 { return trimmed }
        return String(trimmed.prefix(8))
    }
}
