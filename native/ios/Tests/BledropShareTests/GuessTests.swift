import XCTest
@testable import BledropShare

final class GuessTests: XCTestCase {
    private func guesses(_ expected: TextKind, _ texts: String?..., line: UInt = #line) {
        for text in texts {
            XCTAssertEqual(expected, guessKind(text, flaggedSensitive: false), "<\(text ?? "nil")>", line: line)
        }
    }

    func testTextAnAppFlaggedSensitiveIsASecretWhateverItLooksLike() {
        for text in ["see you at 8", "https://example.org/", "ok", String(repeating: "a", count: 2001), "", nil] {
            XCTAssertEqual(.secret, guessKind(text, flaggedSensitive: true), "<\(text ?? "nil")>")
        }
    }

    func testAUrlIsALinkEvenOneThatWouldPassForAPassword() {
        guesses(.link, "https://transit.example.org/planner", " http://example.org/?token=Ab12cd34 \n")
    }

    func testAShortRunOfDigitsIsASecret() {
        guesses(.secret, "4821", "482913", "0123456789", " 482913\n")
        guesses(.text, "482", "01234567890", "4829 13", "482-913")
    }

    func testOneTokenOfEightOrMoreThatMixesKindsOfCharacterIsASecret() {
        guesses(.secret, "Tr0ub4dor&3", "hunter22", "correct-horse", "hunter22\n", "p\u{00E4}ssw\u{00F6}rd1")
    }

    func testATokenOfLettersIsASecretOnlyWithACapitalAfterItsFirstLetter() {
        guesses(.secret, "aBcDeFgH", "pASSWORD", "WEDNESDAy", "McDonalds")
        guesses(.text, "Wednesday", "Greetings", "wednesday", "WEDNESDAY", "\u{00C9}l\u{00E9}phants")
    }

    func testAnEmailAddressIsTextAndWhatOnlyResemblesOneIsASecret() {
        guesses(.text, "user@example.com", "First.Last+tag@mail.example.org", "a_b-c@x1.io")
        guesses(.secret, "user@example", "user@@example.com", "us!er@example.com", "user@example..com", "@example.com", "user@.example")
        XCTAssertEqual(.secret, guessKind("user@example.com", flaggedSensitive: true))
    }

    func testWordsShortTokensAndTokensOfOneKindAreText() {
        guesses(.text, "see you at 8", "hunter2", "password", "PASSWORD", "--------", "Tr0ub4dor &3", "Tr0ub4dor\n&3", "", "   ", nil)
        guesses(.text, "\u{4F60}\u{597D}\u{4E16}\u{754C}\u{4F60}\u{597D}\u{4E16}\u{754C}", "\u{1F511}\u{1F511}\u{1F511}\u{1F511}a")
    }

    func testTextThatLooksLikeASecretAndCannotBeSentAsOneIsText() {
        guesses(.text, "Tr0ub4dor&3" + String(repeating: "a", count: 1990), "Tr0ub\u{07}4dor&3")
    }

    func testSharedTextOpensAsASecretExactlyWhenItIsGuessedToBeOne() {
        func isSecret(_ shared: Shared) -> Bool {
            if case .secret = shared { return true }
            return false
        }
        func isText(_ shared: Shared) -> Bool {
            if case .text = shared { return true }
            return false
        }
        XCTAssertTrue(isSecret(Shared.text("Tr0ub4dor&3", flaggedSensitive: false)))
        XCTAssertTrue(isSecret(Shared.text("see you at 8", flaggedSensitive: true)))
        XCTAssertTrue(isText(Shared.text("see you at 8", flaggedSensitive: false)))
        XCTAssertTrue(isText(Shared.text("https://example.org/", flaggedSensitive: false)))
    }
}
