@testable import BledropShare
import XCTest

/// The code wait runs in a task the pairing thread makes, which cancelling the lap does not
/// reach: closing the share must end it on its own.
@MainActor
final class CodesTests: XCTestCase {
    func testClosingEndsAWaitThatNoCancellationReaches() async throws {
        let codes = Codes()
        let waiting = Task { @MainActor in try await codes.receive() }
        await Task.yield()
        codes.close()
        let code = try await waiting.value
        XCTAssertNil(code)
    }

    func testAWaitAfterCloseAnswersNilAtOnce() async throws {
        let codes = Codes()
        codes.close()
        let code = try await codes.receive()
        XCTAssertNil(code)
    }

    func testACodeReachesTheWait() async throws {
        let codes = Codes()
        let waiting = Task { @MainActor in try await codes.receive() }
        await Task.yield()
        codes.offer("123456")
        let code = try await waiting.value
        XCTAssertEqual("123456", code)
    }
}
