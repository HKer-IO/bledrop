import BledropProtocol
import XCTest
@testable import BledropShare

final class ShareTextTests: XCTestCase {
    private func problem(_ shared: String?) -> ShareTextProblem? {
        if case .failure(let problem) = ShareText.parse(shared, from: "Pixel 9") { return problem }
        return nil
    }

    private func parsed(_ shared: String?, from: String = "Pixel 9") throws -> ShareText {
        try ShareText.parse(shared, from: from).get()
    }

    func testNothingSharedIsEmpty() {
        XCTAssertEqual(.empty, problem(nil))
        XCTAssertEqual(.empty, problem(" \n "))
    }

    func testTextIsTrimmed() throws {
        XCTAssertEqual("https://transit.example.org/x", try parsed("  https://transit.example.org/x\n").body)
    }

    func testALinkIsToldApartFromTextThatHoldsOne() throws {
        XCTAssertEqual("http://nas.local:8123/", try parsed(" http://nas.local:8123/\n").link)
        XCTAssertNil(try parsed("see http://nas.local/").link)
    }

    func testTextPastTheCodePointLimitIsTooLong() throws {
        XCTAssertEqual(String(repeating: "a", count: 2000), try parsed(String(repeating: "a", count: 2000)).body)
        XCTAssertEqual(.tooLong, problem(String(repeating: "a", count: 2001)))
    }

    func testTextWithinTheCodePointLimitThatOverflowsTheEnvelopeIsTooLong() {
        XCTAssertEqual(.tooLong, problem(String(repeating: "漢", count: 2000)))
    }

    func testControlCharactersAreRefused() {
        XCTAssertEqual(.forbiddenCharacter, problem("bell\u{07}"))
    }

    func testTheSenderNameLosesWhatTheWireForbids() throws {
        XCTAssertEqual("Pixel 9", try parsed("hi", from: "Pixel\u{202e} 9\n").from)
        XCTAssertEqual("Phone", try parsed("hi", from: "\u{00}").from)
    }

    private func secret(_ shared: String?, from: String = "Pixel 9") throws -> ShareSecret {
        try ShareSecret.parse(shared, from: from).get()
    }

    private func secretProblem(_ shared: String?) -> ShareTextProblem? {
        if case .failure(let problem) = ShareSecret.parse(shared, from: "Pixel 9") { return problem }
        return nil
    }

    func testASecretIsKeptAsItWasCopiedSpacesAndLineEndsIncluded() throws {
        XCTAssertEqual(" hunter2\n", try secret(" hunter2\n").body)
        XCTAssertEqual(" ", try secret(" ").body)
    }

    func testASecretIsMeasuredInCharactersAndOnePastTheLimitIsTooLong() throws {
        XCTAssertEqual(2000, try secret(String(repeating: "\u{1F511}", count: 2000)).body.unicodeScalars.count)
        XCTAssertEqual(.tooLong, secretProblem(String(repeating: "a", count: 2001)))
    }

    func testNoSecretAndASecretWithControlCharactersAreRefused() {
        XCTAssertEqual(.empty, secretProblem(nil))
        XCTAssertEqual(.empty, secretProblem(""))
        XCTAssertEqual(.forbiddenCharacter, secretProblem("bell\u{07}"))
    }

    func testASecretCarriesTheSenderNameWithoutWhatTheWireForbids() throws {
        XCTAssertEqual("Pixel 9", try secret("hunter2", from: "Pixel\u{202e} 9\n").from)
    }

    func testADeviceIdSurvivesBeingStoredAsHexAndAnythingElseStoredIsNone() {
        let hex = FakePcs.studio.hex
        XCTAssertEqual(32, hex.count)
        XCTAssertEqual("68f53e51", FakePcs.studio.fingerprint)
        XCTAssertEqual(FakePcs.studio, PcKey.parseHex(hex))
        XCTAssertNil(PcKey.parseHex(String(hex.dropLast(1))))
        XCTAssertNil(PcKey.parseHex(String(hex.dropLast(2)) + "zz"))
        XCTAssertNil(PcKey.parseHex(hex + "00"))
        XCTAssertNil(PcKey.parseHex(""))
        // A P-256 key the last target kept before v3 names no PC now.
        XCTAssertNil(PcKey.parseHex("04" + String(repeating: "ab", count: 64)))
    }

    func testThePreviewNamesTheHostOfALinkAndQuotesOtherText() {
        XCTAssertEqual(
            .link(host: "transit.example.org", url: "https://transit.example.org/planner"),
            SharePreview.of(" https://transit.example.org/planner ")
        )
        XCTAssertEqual(.text("see you at 8"), SharePreview.of("see you at 8"))
        XCTAssertEqual(.text(""), SharePreview.of(nil))
    }
}
