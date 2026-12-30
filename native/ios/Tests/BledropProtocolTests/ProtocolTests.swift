import CryptoKit
import XCTest
@testable import BledropProtocol

// Keep in step with native/android/src/test/java/org/bledrop/ProtocolTest.kt.
let cases: [(typed: String, payload: Payload)] = [
    ("x", .text("x")),
    ("https://example.com/a?b=c&d=%20e#frag", .url("https://example.com/a?b=c&d=%20e#frag")),
    ("  https://example.com/ \n", .url("https://example.com/")),
    ("see https://example.com/", .text("see https://example.com/")),
    (String(repeating: "héllo 你好 🙂 ", count: 20), .text(String(repeating: "héllo 你好 🙂 ", count: 20))),
    (String(repeating: "a", count: 2000), .text(String(repeating: "a", count: 2000))),
    ("https://example.com:8443/a?b=c#d", .url("https://example.com:8443/a?b=c#d")),
    ("http://[::1]:8080/", .url("http://[::1]:8080/")),
    ("https://a.com", .url("https://a.com")),
    ("https://a.com/x@y", .url("https://a.com/x@y")),
    ("https://user@evil.com/", .text("https://user@evil.com/")),
    ("https://", .text("https://")),
    ("https:///etc", .text("https:///etc")),
    ("HTTPS://EXAMPLE.COM/", .text("HTTPS://EXAMPLE.COM/")),
    ("https://例え.jp/", .text("https://例え.jp/")),
    ("https://a.com/\u{200B}", .text("https://a.com/\u{200B}")),
    ("https://a.com/\"", .text("https://a.com/\"")),
    ("https://a.com/a\u{85}b", .text("https://a.com/a\u{85}b")),
    ("\u{A0}https://a.com/", .text("\u{A0}https://a.com/")),
    ("\u{1C}https://a.com/", .text("\u{1C}https://a.com/")),
]
let unsendable: Set<String> = ["https://a.com/a\u{85}b", "\u{1C}https://a.com/"]

final class ProtocolTests: XCTestCase {
    func testPayloadForMatchesCases() {
        for (typed, expected) in cases {
            XCTAssertEqual(payload(for: typed), expected, typed)
        }
    }

    func testEveryCaseIsSendableUnlessItHasAForbiddenCharacter() throws {
        for (typed, expected) in cases {
            let message = Message(from: "Pixel", payload: expected)
            if unsendable.contains(typed) {
                XCTAssertThrowsError(try checkSealable(message), typed) {
                    XCTAssertEqual($0 as? ProtocolError, .forbiddenCharacter)
                }
            } else {
                XCTAssertNoThrow(try checkSealable(message), typed)
            }
        }
    }

    func testForbiddenCharactersRejected() throws {
        for (from, text) in [("Pi\u{0}xel", "hello"), ("Pixel", "a\u{0}b"), ("Pi\u{202E}xel", "hello"), ("Pixel", "a\u{7}b")] {
            XCTAssertThrowsError(try checkSealable(Message(from: from, payload: .text(text)))) {
                XCTAssertEqual($0 as? ProtocolError, .forbiddenCharacter)
            }
        }
        XCTAssertNoThrow(try checkSealable(Message(from: "Pixel", payload: .text("🙂\tline\r\n"))))
    }

    func testURLRule() throws {
        for good in ["https://example.com/x", "http://[::1]:8080/", "https://a.com/x@y"] {
            XCTAssertTrue(isURL(good), good)
            XCTAssertNoThrow(try checkSealable(Message(from: "Pixel", payload: .url(good))), good)
        }
        let bad = [
            "file:///etc/passwd", "javascript:alert(1)", "https://a.com and more", "https://a.com\n",
            " https://a.com", "https://user@evil.com/", "https://", "https:///x", "HTTPS://A.COM/",
            "https://例え.jp/", "https://a.com/\u{200B}", "https://a.com/a\u{85}b", "https://a.com/\"",
            "https://a.com/\\", "https://a.com/\u{301}",
        ]
        for url in bad {
            XCTAssertFalse(isURL(url), url)
            XCTAssertThrowsError(try checkSealable(Message(from: "Pixel", payload: .url(url))), url) {
                XCTAssertEqual($0 as? ProtocolError, .notURL)
            }
        }
    }

    func testLengthLimits() throws {
        for body in ["", String(repeating: "a", count: 2001)] {
            XCTAssertThrowsError(try checkSealable(Message(from: "Pixel", payload: .text(body)))) {
                XCTAssertEqual($0 as? ProtocolError, .badLength)
            }
        }
        // With from "Pixel", 1981 two-byte characters are the longest text: what filled one
        // 4096-byte envelope before v3.
        XCTAssertNoThrow(try checkSealable(Message(from: "Pixel", payload: .text(String(repeating: "é", count: 1981)))))
        XCTAssertThrowsError(try checkSealable(Message(from: "Pixel", payload: .text(String(repeating: "é", count: 1982))))) {
            XCTAssertEqual($0 as? ProtocolError, .tooLarge)
        }
    }

    func testNameIsTruncatedAtCharacterBoundaryAndAdvertisedAsShortASCII() {
        XCTAssertEqual(String(data: truncatedName("你好你好你好你好"), encoding: .utf8), "你好你好你好")
        XCTAssertEqual(advertisedNameFor("laika-mbp"), "laika-mb")
        XCTAssertEqual(advertisedNameFor("café"), "caf")
        XCTAssertEqual(advertisedNameFor("你好"), "bledrop")
    }

    func testOpenAllowlist() throws {
        XCTAssertTrue(isOpenableURL("https://example.com/a"))
        XCTAssertTrue(isOpenableURL("https://a.co"))
        XCTAssertFalse(isOpenableURL("http://example.com/"))
        XCTAssertFalse(isOpenableURL("https://localhost/x"))
        XCTAssertFalse(isOpenableURL("https://192.168.1.1/"))
        XCTAssertFalse(isOpenableURL("https://intranet/"))
        XCTAssertEqual(payload(for: "door-code"), .text("door-code"))
    }
}
