import XCTest
@testable import Sidepass

/// A direct send whose channel did not open forgets the kept INFO, so the next read is fresh.
final class V3NotSentTests: XCTestCase {
    func testAChannelThatDidNotOpenIsTold() {
        struct Refused: Error {}
        XCTAssertTrue(V3NotSent.channel(Refused()).isChannel)
    }

    func testOtherFailuresKeepTheInfo() {
        XCTAssertFalse(V3NotSent(why: "connect: timed out").isChannel)
        XCTAssertFalse(V3NotSent.notNearby.isChannel)
    }
}
