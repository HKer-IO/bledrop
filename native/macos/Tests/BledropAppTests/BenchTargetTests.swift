import XCTest
@testable import BledropApp

final class BenchTargetTests: XCTestCase {
    func testATargetIsANamePrefixInAnyCase() {
        XCTAssertTrue(SendController.benchNames("Seeker", "seek"))
        XCTAssertTrue(SendController.benchNames("seeker", "S"))
        XCTAssertTrue(SendController.benchNames("akyl", "AKYL"))
        XCTAssertFalse(SendController.benchNames("akyl", "Seeker"))
        XCTAssertFalse(SendController.benchNames("Se", "Seeker"))
    }
}
