import XCTest
@testable import Sidepass

/// Port of the Android `HomeTest`.
final class HomeTests: XCTestCase {
    func testWithNothingCopiedOrTypedOrOnlyWhiteSpaceThereIsNothingToSend() {
        for copied in [nil, "", " \n"] as [String?] {
            XCTAssertEqual(.empty, paste(copied, sensitive: false))
            XCTAssertEqual(.empty, paste(copied, sensitive: true))
        }
    }

    func testACopiedBookIsCutToWhatCanBeHandedToTheSheet() {
        guard case .copied(let text, _) = paste(String(repeating: "a", count: 500_000), sensitive: false) else {
            return XCTFail("a copied book is not pasted")
        }
        // Android counts String.length, UTF-16 units.
        XCTAssertEqual(pasteMost, text.utf16.count)
    }

    func testWhatWasCopiedIsPassedOnAsItWasWithItsFlagAndItDoesNotPrint() {
        let pasted = paste(" hunter2\n", sensitive: true)
        guard case .copied(let text, let sensitive) = pasted else { return XCTFail("\(pasted)") }

        XCTAssertEqual(" hunter2\n", text)
        XCTAssertTrue(sensitive)
        guard case .copied(_, let plainSensitive) = paste("see you at 8", sensitive: false) else {
            return XCTFail("plain text is not pasted")
        }
        XCTAssertFalse(plainSensitive)
        XCTAssertFalse(String(describing: pasted).contains("hunter2"))
        XCTAssertFalse("\(pasted)".contains("hunter2"))
    }
}
