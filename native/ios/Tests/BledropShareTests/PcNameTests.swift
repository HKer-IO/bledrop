import XCTest
@testable import BledropShare

final class PcNameTests: XCTestCase {
    func testAnOrdinaryNameIsKeptAsItIs() {
        XCTAssertEqual("Studio-PC", pcName("Studio-PC"))
        XCTAssertEqual("Mika's MacBook Air", pcName("Mika's MacBook Air"))
        XCTAssertEqual("書斎のPC", pcName("書斎のPC"))
    }

    func testNewlinesTabsAndRunsOfSpacesBecomeOneSpace() {
        XCTAssertEqual("Studio PC 2", pcName("  Studio\r\nPC\t   2\n"))
        XCTAssertEqual("Studio PC", pcName("Studio\u{2028}PC"))
    }

    func testControlCharactersAreDropped() {
        XCTAssertEqual("StudioPC", pcName("Stu\u{07}dio\u{00}PC\u{7f}\u{9b}"))
    }

    func testBidiOverridesAndIsolatesAreDroppedSoTheNameReadsInTheOrderItWasSent() {
        XCTAssertEqual("Studiognp.exe", pcName("Studio\u{202E}gnp.exe"))
        XCTAssertEqual("Studio-PC", pcName("\u{2066}Studio\u{2069}-\u{200F}PC\u{061C}"))
    }

    func testANamePaddedWithInvisibleCharactersIsTheNameWithoutThem() {
        XCTAssertEqual("Studio-PC", pcName("Stu\u{200B}dio-\u{200D}PC\u{FEFF}\u{2060}"))
    }

    func testALongNameIsCutAt20CharactersNeverInsideOne() {
        XCTAssertEqual(String(repeating: "a", count: 20), pcName(String(repeating: "a", count: 500)))
        XCTAssertEqual(String(repeating: "😀", count: 20), pcName(String(repeating: "😀", count: 30)))
        XCTAssertEqual(String(repeating: "a", count: 19), pcName(String(repeating: "a", count: 19) + " b"))
    }

    func testANameWithNothingLeftIsUnnamedPc() {
        XCTAssertEqual("Unnamed PC", pcName(""))
        XCTAssertEqual("Unnamed PC", pcName(" \n\t"))
        XCTAssertEqual("Unnamed PC", pcName("\u{202E}\u{200B}\u{07}"))
    }
}
