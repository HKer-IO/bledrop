import XCTest
@testable import BledropProtocol

private struct PromptVectorFile: Decodable {
    struct Rules: Decodable {
        let previewChars: Int
        let siteOpenMax: Int
        let fingerprintDigits: Int
        let fingerprintCase: String
        let timeoutSeconds: Int
    }

    struct Expect: Decodable {
        let title: String
        let site: String?
        let preview: String
        let truncated: Bool
        let chars: Int
        let lines: Int
        let open: Bool
        /// False when absent.
        let openExplicit: Bool?
        let bodyLines: [String]
    }

    struct Case: Decodable {
        let id: String
        let from: String
        let type: String
        let body: String
        let senderKeyFingerprint: String?
        let expect: Expect
    }

    let rules: Rules
    let cases: [Case]
}

final class PromptVectorTests: XCTestCase {
    private static let file: PromptVectorFile = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../../../vectors/prompt-v1.json")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(PromptVectorFile.self, from: Data(contentsOf: url))
    }()

    func testRules() {
        let r = Self.file.rules
        XCTAssertEqual(r.previewChars, PromptModel.previewChars)
        XCTAssertEqual(r.siteOpenMax, PromptModel.siteOpenMax)
        XCTAssertEqual(r.timeoutSeconds, PromptModel.timeoutSeconds)
        XCTAssertEqual(r.fingerprintDigits, 8)
        XCTAssertEqual(r.fingerprintCase, "lower")
    }

    /// A v3 ANON secret reaches the prompt with no key: nothing vouches for its sender.
    func testSecretWithNoKeyIsUnverified() {
        let view = PromptModel.make(Message(from: "Alice's MacBook", payload: .secret("door 4512")))
        XCTAssertEqual(view.title, "Secret from \"Alice's MacBook\" (not paired)")
        XCTAssertFalse(view.title.contains("trusted"))
    }

    func testCases() throws {
        for c in Self.file.cases {
            let payload: Payload
            switch c.type {
            case "url": payload = .url(c.body)
            case "secret": payload = .secret(c.body)
            case "transfer": payload = .transfer(c.body)
            default: payload = .text(c.body)
            }
            let view = PromptModel.make(
                Message(from: c.from, payload: payload),
                senderKeyFingerprint: c.senderKeyFingerprint
            )
            let e = c.expect
            XCTAssertEqual(view.title, e.title, c.id)
            XCTAssertEqual(view.site, e.site, c.id)
            XCTAssertEqual(view.preview, e.preview, c.id)
            XCTAssertEqual(view.truncated, e.truncated, c.id)
            XCTAssertEqual(view.chars, e.chars, c.id)
            XCTAssertEqual(view.lines, e.lines, c.id)
            XCTAssertEqual(view.open, e.open, c.id)
            XCTAssertEqual(view.openExplicit, e.openExplicit ?? false, c.id)
            XCTAssertEqual(view.bodyLines, e.bodyLines, c.id)
        }
    }
}
