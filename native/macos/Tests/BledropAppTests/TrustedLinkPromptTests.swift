import BledropProtocol
import XCTest
@testable import BledropApp

/// A link that opens only because its sender is trusted takes the Open action; a click on the
/// notification body copies it (`SPEC.md` §9).
@MainActor
final class TrustedLinkPromptTests: XCTestCase {
    private func view(_ url: String, trusted: Bool) -> PromptView {
        PromptModel.make(Message(from: "Pixel", payload: .url(url)), senderKeyFingerprint: trusted ? "e758e735" : nil)
    }

    func testALinkThatOpensOnlyWhenTrustedIsOpenedByItsActionAndCopiedByABodyClick() {
        let local = view("http://192.168.1.50:8080/", trusted: true)
        XCTAssertEqual(NotificationPrompter.category(for: local, isTransfer: false), NotificationPrompter.categoryTrustedURL)
        XCTAssertEqual(NotificationPrompter.bodyAction(NotificationPrompter.categoryTrustedURL), .copy)
        XCTAssertTrue(NotificationPrompter.mayOpen(local, "http://192.168.1.50:8080/"))
        XCTAssertEqual(
            NotificationPrompter.linkLines(local),
            ["Not encrypted (http).", "On your local network.", "Sender key e758e735"]
        )
    }

    func testAnOrdinaryLinkStillOpensOnABodyClickTrustedOrNot() {
        for trusted in [false, true] {
            let https = view("https://example.com/", trusted: trusted)
            XCTAssertEqual(NotificationPrompter.category(for: https, isTransfer: false), NotificationPrompter.categoryURL)
            XCTAssertEqual(NotificationPrompter.bodyAction(NotificationPrompter.categoryURL), .open)
            XCTAssertTrue(NotificationPrompter.mayOpen(https, "https://example.com/"))
        }
    }

    func testAnUnsignedOrUnpinnedLocalLinkHasNoOpen() {
        let local = view("http://192.168.1.50:8080/", trusted: false)
        XCTAssertEqual(local.title, "Link from \"Pixel\" (not paired)")
        XCTAssertEqual(NotificationPrompter.category(for: local, isTransfer: false), NotificationPrompter.categoryText)
        XCTAssertFalse(NotificationPrompter.mayOpen(local, "http://192.168.1.50:8080/"))
    }

    /// Open checks the payload again, under the allowlist the prompt was shown for.
    func testOpenChecksTheLinkAgain() {
        let trustedLocal = view("http://nas.local/", trusted: true)
        XCTAssertFalse(NotificationPrompter.mayOpen(trustedLocal, "http://127.0.0.1/"))
        let https = view("https://example.com/", trusted: false)
        XCTAssertFalse(NotificationPrompter.mayOpen(https, "http://nas.local/"))
    }
}
