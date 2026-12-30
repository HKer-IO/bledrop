import XCTest
@testable import BledropBLE

final class DeclinesTests: XCTestCase {
    func testThreeDeclinesInTenMinutesDeclineThatPeerOnly() {
        let d = V3Declines()
        let t0 = Date()
        for i in 0..<2 {
            d.record("A", "Pixel", now: t0 + Double(i))
            XCTAssertFalse(d.blocked("A", "Pixel", now: t0 + Double(i)))
        }
        d.record("A", "Pixel", now: t0 + 2)
        XCTAssertTrue(d.blocked("A", "Pixel", now: t0 + 3))
        // Another name from that device, or that name from another, is another peer.
        XCTAssertFalse(d.blocked("A", "Laptop", now: t0 + 3))
        XCTAssertFalse(d.blocked("B", "Pixel", now: t0 + 3))
    }

    func testDeclinesOlderThanTenMinutesDoNotCount() {
        let d = V3Declines()
        let t0 = Date()
        for i in 0..<3 { d.record("A", "Pixel", now: t0 + Double(60 * i)) }
        XCTAssertTrue(d.blocked("A", "Pixel", now: t0 + V3Declines.window - 1))
        XCTAssertFalse(d.blocked("A", "Pixel", now: t0 + V3Declines.window + 121))
    }

    func testOldPeersAreForgotten() {
        let d = V3Declines()
        let t0 = Date()
        d.record("A", "Pixel", now: t0)
        d.record("B", "Other", now: t0 + V3Declines.window + 1)
        XCTAssertEqual(1, d.peers)
    }
}
