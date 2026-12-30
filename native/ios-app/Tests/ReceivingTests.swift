import XCTest
@testable import Sidepass

/// Port of the Android `ReceivingTest`.
final class ReceivingTests: XCTestCase {
    private let words = BundleWords(language: "en")!
    private let key = "54d0d493"

    func testNothingRunsWithTheAppClosedAndTheSwitchOff() {
        XCTAssertEqual(.off, receiveMode(background: false, inFront: false, permitted: true, canNotify: true))
    }

    func testTheAppInFrontIsEnoughAndSoIsTheSwitch() {
        XCTAssertEqual(.on, receiveMode(background: false, inFront: true, permitted: true, canNotify: true))
        XCTAssertEqual(.on, receiveMode(background: true, inFront: false, permitted: true, canNotify: true))
    }

    func testItNeverReceivesWithoutAWayToAsk() {
        XCTAssertEqual(.needsNotifications, receiveMode(background: true, inFront: true, permitted: true, canNotify: false))
    }

    func testAMissingBluetoothPermissionIsNamedBeforeNotifications() {
        XCTAssertEqual(.needsPermission, receiveMode(background: true, inFront: false, permitted: false, canNotify: false))
    }

    func testReceivingSaysHowThePcSeesThisPhoneAndSpellsTheKeyForAScreenReader() {
        XCTAssertEqual(
            .receiving(ReceivePanel.Identity(
                shown: "Receiving as Pixel 8, key 54d0d493.",
                spoken: "Receiving as Pixel 8, key 5 4 d 0 d 4 9 3."
            )),
            presentReceive(words, .on, name: "Pixel 8", key: key)
        )
    }

    func testReceivingBeforeThisPhonesKeyIsKnownShowsNoName() {
        XCTAssertEqual(.receiving(nil), presentReceive(words, .on, name: nil, key: nil))
        XCTAssertEqual(.receiving(nil), presentReceive(words, .on, name: "Pixel 8", key: nil))
    }

    /// iOS wording: "Bluetooth permission", where Android names "the Nearby devices permission".
    func testAMissingBluetoothPermissionGivesTheReasonAndAllow() {
        XCTAssertEqual(
            .notReceiving(reason: "Sidepass needs Bluetooth permission to be found by other devices.", fix: "Allow"),
            presentReceive(words, .needsPermission, name: "Pixel 8", key: key)
        )
    }

    func testBlockedNotificationsGiveTheReasonAndAllow() {
        XCTAssertEqual(
            .notReceiving(reason: "Sidepass needs notifications to ask before it keeps anything.", fix: "Allow"),
            presentReceive(words, .needsNotifications, name: "Pixel 8", key: key)
        )
    }

    func testReceivingThatIsOffHasNothingToAllow() {
        XCTAssertEqual(.notReceiving(reason: nil, fix: nil), presentReceive(words, .off, name: "Pixel 8", key: key))
    }

    func testALinkShowsItsHostOnALineOfItsOwnAndCanOpen() {
        let prompt = presentPrompt(words, .link(from: "akyl", url: "https://example.org/a/b", authority: "example.org"))

        XCTAssertEqual("Link from \"akyl\" (not paired)", prompt.title)
        XCTAssertEqual(["example.org", "https://example.org/a/b"], prompt.lines)
        XCTAssertTrue(prompt.canOpen)
        XCTAssertTrue(prompt.canCopy)
    }

    func testALinkFromATrustedSenderThatOnlyTrustOpensSaysWhyAndOpensOnlyByItsButton() {
        let url = "http://192.168.1.50:8080/"
        let prompt = presentPrompt(words, .trustedLink(from: "akyl", url: url, authority: "192.168.1.50:8080", senderKey: "e23f7162"))

        XCTAssertEqual("Link from \"akyl\" (paired)", prompt.title)
        XCTAssertEqual(
            ["192.168.1.50:8080", "Not encrypted (http).", "On your local network.", "Sender key e23f7162", url],
            prompt.lines
        )
        XCTAssertTrue(prompt.canOpen)
        XCTAssertTrue(prompt.openExplicit)
        XCTAssertTrue(prompt.canCopy)
    }

    func testAnOrdinaryLinkFromATrustedSenderNamesItsKeyAndNothingMore() {
        let prompt = presentPrompt(words, .trustedLink(from: "akyl", url: "https://example.org/a", authority: "example.org", senderKey: "e23f7162"))

        XCTAssertEqual(["example.org", "Sender key e23f7162", "https://example.org/a"], prompt.lines)
        XCTAssertTrue(prompt.canOpen)
        XCTAssertFalse(prompt.openExplicit)
    }

    /// A link that neither allowlist lets open offers Copy and no Open (`SPEC.md` §7.2).
    func testALinkTheStandardAllowlistRefusesOffersNoOpen() {
        for url in ["https://127.1/", "https://0x7f.1/", "https://localhost./", "http://example.org/", "https://192.168.1.5/"] {
            let prompt = presentPrompt(words, .link(from: "akyl", url: url, authority: "site"))
            XCTAssertFalse(prompt.canOpen, url)
            XCTAssertTrue(prompt.canCopy, url)
        }
    }

    /// A trusted sender's link to what the trusted allowlist refuses gets no reason lines,
    /// no explicit Open and, as for any sender, no Open at all.
    func testATrustedSendersLinkTheAllowlistRefusesOpensAsAnUnsignedOne() {
        for (url, authority) in [
            ("http://127.0.0.1:8080/", "127.0.0.1:8080"), ("http://localhost:3000/", "localhost:3000"),
            ("http://169.254.169.254/", "169.254.169.254"),
        ] {
            let prompt = presentPrompt(words, .trustedLink(from: "akyl", url: url, authority: authority, senderKey: "e23f7162"))
            XCTAssertEqual([authority, "Sender key e23f7162", url], prompt.lines, url)
            XCTAssertFalse(prompt.canOpen, url)
            XCTAssertFalse(prompt.openExplicit, url)
            XCTAssertTrue(prompt.canCopy, url)
        }
    }

    func testTextNeverOpens() {
        let prompt = presentPrompt(words, .text(from: "akyl", body: "hello"))

        XCTAssertEqual("Text from \"akyl\" (not paired)", prompt.title)
        XCTAssertEqual("Text from \"akyl\" (paired)", presentPrompt(words, .text(from: "akyl", body: "hello", paired: true)).title)
        XCTAssertFalse(prompt.canOpen)
    }

    func testLongTextIsCutAndSaysHowLongItReallyIs() {
        let prompt = presentPrompt(words, .text(from: "akyl", body: String(repeating: "a", count: 300) + "\nb"))

        XCTAssertEqual(String(repeating: "a", count: previewChars) + "…", prompt.lines[0])
        XCTAssertEqual("Cut short: 302 characters, 2 lines in all", prompt.lines[1])
    }

    func testASecretFromAPairIsTrustedIsNotShownAndNeverOpens() {
        let prompt = presentPrompt(words, .secret(from: "akyl", length: 14, senderKey: "e23f7162"))

        XCTAssertEqual("Secret from \"akyl\" (paired)", prompt.title)
        XCTAssertEqual(["14 characters, hidden here", "Sender key e23f7162"], prompt.lines)
        XCTAssertTrue(prompt.canCopy)
        XCTAssertFalse(prompt.canOpen)
    }

    func testASecretWithNoKeyIsUnverifiedAndShowsNoKey() {
        let prompt = presentPrompt(
            words,
            .secret(from: "akyl", length: 14, senderKey: nil)
        )

        XCTAssertEqual("Secret from \"akyl\" (not paired)", prompt.title)
        XCTAssertEqual(["14 characters, hidden here"], prompt.lines)
        XCTAssertTrue(prompt.canCopy)
        XCTAssertFalse(prompt.canOpen)
    }

    private func files(_ source: Arrival.Transfer.Source) -> Arrival.Transfer {
        Arrival.Transfer(
            from: "akyl",
            items: [Arrival.Transfer.Item(name: "a.txt", size: 12), Arrival.Transfer.Item(name: "b.jpg", size: 2048)],
            source: source,
            senderKey: "e23f7162"
        )
    }

    func testFilesFromAnUnpairedV3SenderAreUnverifiedAndShowNoKey() {
        var t = files(.localNetwork("http://192.168.1.5:8080/v3/00"))
        t.senderKey = nil
        let prompt = presentPrompt(words, .transfer(t))
        XCTAssertEqual(prompt.title, "Files from \"akyl\" (not paired)")
        XCTAssertFalse(prompt.lines.contains { $0.hasPrefix("Sender key") })
        XCTAssertTrue(prompt.canAccept)
    }

    func testFilesNameEachFileItsSizeAndWhereAcceptFetchesFrom() {
        let prompt = presentPrompt(words, .transfer(files(.localNetwork("http://192.168.1.5:8080/x"))))

        XCTAssertEqual("Files from \"akyl\" (paired)", prompt.title)
        XCTAssertEqual("2 files, 2.0 KB", prompt.lines[0])
        XCTAssertTrue(prompt.lines.contains("a.txt (12 B)"))
        XCTAssertTrue(prompt.lines.contains("b.jpg (2.0 KB)"))
        XCTAssertTrue(prompt.lines.contains("Accept fetches from the local network."))
        XCTAssertTrue(prompt.lines.contains("Sender key e23f7162"))
        XCTAssertTrue(prompt.canAccept)
        XCTAssertFalse(prompt.canCopy)
        XCTAssertFalse(prompt.canOpen)
    }

    func testFilesOnlyTheCocCarriesSayAcceptFetchesOverBluetooth() {
        let prompt = presentPrompt(words, .transfer(files(.bluetooth)))
        XCTAssertTrue(prompt.lines.contains("Accept fetches over Bluetooth, which is slow for large files."))
        XCTAssertFalse(prompt.lines.contains("Accept fetches from the local network."))
        XCTAssertTrue(prompt.canAccept)
    }

    func testATransferThatCannotBeFetchedSafelyOffersNoAccept() {
        XCTAssertFalse(presentPrompt(words, .transfer(files(.unusable))).canAccept)
    }

    func testANameThatWouldLeaveTheFolderOrHideItsEndingIsRefused() {
        XCTAssertEqual("report.pdf", reducedName("report.pdf"))
        XCTAssertNil(reducedName("../report.pdf"))
        XCTAssertNil(reducedName("a/b"))
        XCTAssertNil(reducedName("a\\b"))
        XCTAssertNil(reducedName(".."))
        XCTAssertNil(reducedName(""))
        XCTAssertNil(reducedName("evil\u{202E}gpj.exe"))
        XCTAssertNil(reducedName("a\nb"))
    }

    func testCharactersThatReorderOrHideTextAreSpelledOut() {
        XCTAssertEqual("evil[U+202E]gpj.exe", visible("evil\u{202E}gpj.exe"))
        XCTAssertEqual("a[U+200B]b", visible("a\u{200B}b"))
        let title = presentPrompt(words, .text(from: "\u{202E}x", body: "hi")).title
        let quoted = title.split(separator: "\"", omittingEmptySubsequences: false)
        XCTAssertEqual("[U+202E]x", quoted.count > 1 ? String(quoted[1]) : title)
    }

    /// As Android: leaving with a prompt up takes the radio off the air, coming back puts it on.
    func testRadioStep() {
        XCTAssertEqual(.leave, radioStep(on: false, busy: false, off: false))
        XCTAssertEqual(.quiet, radioStep(on: false, busy: true, off: false))
        XCTAssertEqual(.quiet, radioStep(on: false, busy: true, off: true))
        XCTAssertEqual(.again, radioStep(on: true, busy: true, off: true))
        XCTAssertEqual(.run, radioStep(on: true, busy: false, off: false))
    }

    /// Android says Bluetooth is off in its receiving notification; iOS says it on the home screen.
    func testBluetoothOffIsSaid() {
        XCTAssertEqual(
            .notReceiving(reason: words.text("receive_bluetooth_off"), fix: nil),
            presentReceive(words, .on, name: nil, key: nil, bluetoothOff: true)
        )
        XCTAssertEqual(.notReceiving(reason: nil, fix: nil), presentReceive(words, .off, name: nil, key: nil, bluetoothOff: true))
    }
}
