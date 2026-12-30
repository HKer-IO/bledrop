import AppKit
import BledropV3
import XCTest

@testable import BledropApp

final class SecretCopyTests: XCTestCase {
    /// A secret goes on the clipboard marked for clipboard managers; text goes plain.
    @MainActor
    func testASecretIsMarkedConcealedAndTransientAndTextIsNot() {
        let board = NSPasteboard(name: .init("bledrop-secret-copy-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        NotificationPrompter.copy("door-code-4821", secret: true, to: board)
        XCTAssertEqual(board.string(forType: .string), "door-code-4821")
        let types = board.types ?? []
        XCTAssertTrue(types.contains(NotificationPrompter.concealed))
        XCTAssertTrue(types.contains(NotificationPrompter.transient))

        NotificationPrompter.copy("https://example.org", secret: false, to: board)
        XCTAssertEqual(board.string(forType: .string), "https://example.org")
        XCTAssertFalse((board.types ?? []).contains(NotificationPrompter.concealed))
        XCTAssertFalse((board.types ?? []).contains(NotificationPrompter.transient))
    }
}

final class SendClipboardMarkTests: XCTestCase {
    /// Send Clipboard sends a clip a password manager marked concealed as a secret, and anything
    /// else as text.
    func testAConcealedClipIsASecretAndAPlainOneIsNot() {
        let board = NSPasteboard(name: .init("bledrop-send-mark-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("hunter2", forType: .string)
        XCTAssertFalse(SendController.markedSecret(board))
        board.setData(Data(), forType: NotificationPrompter.concealed)
        XCTAssertTrue(SendController.markedSecret(board))
        board.clearContents()
        XCTAssertFalse(SendController.markedSecret(board))
    }
}

final class SendListTests: XCTestCase {
    private func pair(_ c: Character, _ name: String, _ created: UInt64) -> V3Pair {
        V3Pair(deviceId: String(repeating: c, count: 32), name: name, psk: String(repeating: "0", count: 64), created: created)
    }

    func testTheLastTargetLeadsThenTheNewestPairings() {
        let pairs = [pair("a", "Mac", 1), pair("b", "iPhone", 2), pair("c", "iPad", 3)]
        XCTAssertEqual(SendController.listed(pairs, last: nil).map(\.name), ["iPad", "iPhone", "Mac"])
        XCTAssertEqual(SendController.listed(pairs, last: String(repeating: "a", count: 32)).map(\.name), ["Mac", "iPad", "iPhone"])
        XCTAssertEqual(SendController.listed(pairs, last: "gone").map(\.name), ["iPad", "iPhone", "Mac"])
        XCTAssertTrue(SendController.listed([], last: nil).isEmpty)
    }
}
