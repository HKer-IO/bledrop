import BledropProtocol
import CoreBluetooth
import XCTest
@testable import BledropBLE

final class UUIDTests: XCTestCase {
    func testUUIDsMatchTheSpec() {
        XCTAssertEqual(BledropCBUUID.service.uuidString, "B1ED0000-7E57-4C1B-9A3D-5D2C0F1E8A01")
        XCTAssertEqual(BledropCBUUID.name.uuidString, "B1ED0002-7E57-4C1B-9A3D-5D2C0F1E8A01")
        XCTAssertEqual(V3GATT.info.uuidString, "6C6A0001-2C8B-4A8E-9B1E-7A3C5F0D0001")
    }
}

final class ReadinessTests: XCTestCase {
    func testOnlyPoweredOnIsReadyAndOnlyTransientStatesWait() throws {
        XCTAssertNoThrow(try XCTUnwrap(readiness(.poweredOn)).get())
        XCTAssertNil(readiness(.unknown))
        XCTAssertNil(readiness(.resetting))
        for state: CBManagerState in [.poweredOff, .unauthorized, .unsupported] {
            XCTAssertThrowsError(try XCTUnwrap(readiness(state)).get()) {
                XCTAssertEqual($0 as? BLEError, .unavailable(state))
            }
        }
    }
}

final class PendingTests: XCTestCase {
    let queue = DispatchQueue(label: "test")

    func testFinishResumesTheWaiterAndTheSlotTakesTheNextOperation() async throws {
        let pending = Pending<Int>(queue: queue)
        let first = try await pending.wait { pending.finish(.success(1)) }
        let second = try await pending.wait { pending.finish(.success(2)) }
        XCTAssertEqual([first, second], [1, 2])
    }

    func testFailureReachesTheWaiter() async {
        let pending = Pending<Int>(queue: queue)
        do {
            _ = try await pending.wait { pending.finish(.failure(BLEError.notBledrop)) }
            XCTFail("finished")
        } catch {
            XCTAssertEqual(error as? BLEError, .notBledrop)
        }
    }

    func testTimeoutFailsAndALateResponseCannotFinishALaterOperation() async {
        let pending = Pending<Int>(queue: queue)
        do {
            _ = try await pending.wait(timeout: 0.05) {}
            XCTFail("finished")
        } catch {
            XCTAssertEqual(error as? BLEError, .timeout)
        }
        queue.sync { pending.finish(.success(1)) }
        do {
            _ = try await pending.wait { pending.finish(.success(2)) }
            XCTFail("a timed-out link took another operation")
        } catch {
            XCTAssertEqual(error as? BLEError, .timeout)
        }
    }

    func testSecondOperationWhileOneWaitsIsBusyAndCloseFailsTheFirst() async throws {
        let pending = Pending<Int>(queue: queue)
        let started = expectation(description: "first operation started")
        let first = Task { try await pending.wait(timeout: nil) { started.fulfill() } }
        await fulfillment(of: [started], timeout: 5)
        do {
            _ = try await pending.wait { pending.finish(.success(2)) }
            XCTFail("two operations in flight")
        } catch {
            XCTAssertEqual(error as? BLEError, .busy)
        }
        queue.sync { pending.close(BLEError.disconnected) }
        do {
            _ = try await first.value
            XCTFail("finished after close")
        } catch {
            XCTAssertEqual(error as? BLEError, .disconnected)
        }
    }
}

/// docs/platform-support.md compares this line across platforms, key for key.
final class SendTimingTests: XCTestCase {
    func testTheLineHasEveryKeyInOrderAndMinusOneForAPhaseThatDidNotHappen() async throws {
        let timing = SendTiming(kind: "secret")
        timing.carrier = "l2cap"
        timing.kem = "pin"
        await SendTiming.$current.withValue(timing) {
            SendTiming.current?.add(.connect, 120.4)
            // A reconnect adds to the first connect.
            SendTiming.current?.add(.connect, 10)
            let sealed = SendTiming.sealing { 7 }
            XCTAssertEqual(7, sealed)
        }
        timing.add(.write, 30)
        let pattern = #"^bledrop timing kind=secret carrier=l2cap kem=pin connect_ms=130 discover_ms=-1 kem_ms=-1 seal_ms=\d+ write_ms=30 ack_ms=-1 total_ms=\d+$"#
        XCTAssertNotNil(timing.line.range(of: pattern, options: .regularExpression), timing.line)
    }

    func testNothingIsTimedOutsideASend() {
        XCTAssertNil(SendTiming.current)
        XCTAssertEqual(3, SendTiming.sealing { 3 })
    }
}
