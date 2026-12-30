import XCTest

/// Safari → Share → Sidepass opens the system sheet over Safari.
final class ShareExtensionUITests: XCTestCase {
    @available(iOS 16.4, *)
    func testSharingFromSafariOpensTheSheet() throws {
        continueAfterFailure = false
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        safari.open(URL(string: "https://example.org/a/b")!)
        let share = safari.buttons["Share"]
        if !share.waitForExistence(timeout: 8) {
            // Safari 26 keeps Share behind the "…" button at the bottom right.
            let more = safari.buttons.matching(NSPredicate(format: "label IN %@", ["More", "Page Menu", "More Options", "Menu"])).firstMatch
            if more.exists { more.tap() } else {
                safari.coordinate(withNormalizedOffset: CGVector(dx: 0.91, dy: 0.935)).tap()
            }
        }
        XCTAssertTrue(share.waitForExistence(timeout: 10), "no Share button")
        share.tap()
        // A newly installed app is not in the row yet, only in its More list.
        var sidepass = safari.cells.matching(identifier: "shareCell")["Sidepass"]
        if !sidepass.waitForExistence(timeout: 5) {
            safari.cells.matching(identifier: "shareCell")["More"].tap()
            sleep(2)
            sidepass = safari.descendants(matching: .any).matching(NSPredicate(format: "label == 'Sidepass'")).firstMatch
        }
        XCTAssertTrue(sidepass.waitForExistence(timeout: 5), "Sidepass not offered")
        sidepass.tap()
        let header = safari.staticTexts["example.org"]
        XCTAssertTrue(header.waitForExistence(timeout: 10), "no sheet")
        // While the field is up the card's swipe does nothing, as on the app's sheet.
        header.tap()
        let field = safari.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no field")
        safari.buttons["Cancel"].swipeDown(velocity: .fast)
        let top = safari.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))
        top.press(forDuration: 0.05, thenDragTo: safari.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)), withVelocity: .fast, thenHoldForDuration: 0)
        sleep(1)
        XCTAssertTrue(field.exists, "a swipe dropped the field")
        safari.buttons["Cancel"].tap()
        XCTAssertTrue(header.waitForExistence(timeout: 5))

        let shot = ProcessInfo.processInfo.environment["SHEET_SHOT"]
        if let shot { try XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: shot)) }

        // Closing the share ends the extension, and Safari's share sheet goes with it.
        let close = safari.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "no Close")
        close.tap()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: header)
        expectation(for: gone, evaluatedWith: safari.cells.matching(identifier: "shareCell").firstMatch)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(safari.webViews.firstMatch.isHittable, "Safari is still covered")
    }
}
