import XCTest

/// Each home tile does something when tapped: the unit tests cannot see a gesture swallowed.
final class HomeTilesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    func testPasteWithNothingCopiedOpensTheField() {
        UIPasteboard.general.items = []
        app.buttons["Paste and send"].tap()
        XCTAssertTrue(app.textFields["Link, text or secret"].waitForExistence(timeout: 5))
    }

    func testHoldingPasteOpensTheField() {
        app.buttons["Paste and send"].press(forDuration: 0.8)
        XCTAssertTrue(app.textFields["Link, text or secret"].waitForExistence(timeout: 5))
    }

    func testFilesOpensThePicker() {
        app.buttons["Send files"].tap()
        // The document browser runs in another process; its Cancel button shows in this tree.
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 10))
    }

    func testPhotosOpensThePicker() {
        app.buttons["Send photos"].tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 10) || app.navigationBars.firstMatch.waitForExistence(timeout: 1))
    }
}

/// A whole paste with a fake radio: sent, the sheet goes, and the app still answers.
final class PasteSendsUITests: XCTestCase {
    func testAfterASendTheAppStillAnswers() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fakeRadio"]
        app.launch()
        for round in 1...2 {
            // Typed, not pasted: a clipboard the test runner wrote asks "Allow Paste" first.
            app.buttons["Paste and send"].press(forDuration: 0.8)
            let field = app.textFields["Link, text or secret"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.typeText("hello \(round)")
            app.buttons["Send"].tap()
            // With no last PC the picker waits for a tap; with one, it goes by itself after the
            // one second ring. Watch for both, since Sent shows for only a moment.
            let pick = app.buttons["Send to Studio"]
            let sent = app.staticTexts["Sent to Studio"]
            let until = Date().addingTimeInterval(10)
            while !sent.exists, Date() < until {
                if pick.exists { pick.tap() }
            }
            XCTAssertTrue(sent.exists, "round \(round): not sent")
            // Sent closes by itself after a moment.
            let gone = NSPredicate(format: "exists == false")
            expectation(for: gone, evaluatedWith: app.staticTexts["Sent to Studio"])
            waitForExpectations(timeout: 10)
            XCTAssertTrue(app.buttons["Paste and send"].isHittable, "round \(round): home does not answer")
        }
    }
}

/// Choosing photos opens the sheet with them.
final class PhotosSendUITests: XCTestCase {
    func testChosenPhotosOpenTheSheet() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fakeRadio"]
        app.launch()
        app.buttons["Send photos"].tap()
        let photo = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 10), "no photos in the picker")
        // The picker runs in another process: its cells take a tap by position only.
        photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let add = app.buttons["Add"].exists ? app.buttons["Add"] : app.buttons["Done"]
        add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        // The sheet's header names the photo by its own name, not a temporary file's.
        let named = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'IMG_'")).firstMatch
        XCTAssertTrue(named.waitForExistence(timeout: 15), "no sheet naming the photo after choosing it")
    }
}

/// The system sheet keeps Android's rules for leaving it.
final class SheetLeavingUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-fakeRadio", "-fakeRadioSlow"]
        app.launch()
    }

    private func openField() -> XCUIElement {
        app.buttons["Paste and send"].press(forDuration: 0.8)
        let field = app.textFields["Link, text or secret"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        return field
    }

    /// The share on screen while the slow PC takes it.
    private func sending() -> XCUIElement {
        let field = openField()
        field.typeText("hello")
        app.buttons["Send"].tap()
        // With no last PC the picker waits for one tap; with one, the send goes by itself.
        let sending = app.staticTexts["Sending to Studio"]
        let pick = app.buttons["Send to Studio"]
        let until = Date().addingTimeInterval(10)
        while !sending.exists, !pick.exists, Date() < until { _ = sending.waitForExistence(timeout: 0.5) }
        if !sending.exists, pick.exists { pick.tap() }
        XCTAssertTrue(sending.waitForExistence(timeout: 10), "never sending")
        return sending
    }

    private func gone(_ element: XCUIElement) {
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
        waitForExpectations(timeout: 5)
    }

    /// A tap above the sheet closes the share, and does not reach the tile under it.
    func testATapAboveClosesTheShare() {
        let sending = sending()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.25)).tap()
        gone(sending)
        XCTAssertTrue(app.buttons["Paste and send"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Paste and send"].isHittable, "a tile under the tap opened something")
    }

    func testASwipeDownClosesTheShare() {
        let sending = sending()
        // A drag from near the sheet's top to the bottom of the screen, as a thumb does.
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.midX, dy: sending.frame.minY - 20))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        gone(sending)
        XCTAssertTrue(app.buttons["Paste and send"].isHittable)
    }

    /// What was typed is too easy to throw away: neither a tap above nor a swipe takes it.
    func testTheFieldStaysThroughATapAboveAndASwipe() {
        openField().typeText("keep me")
        // Found by kind: once it holds text the field no longer carries its placeholder as a label.
        let field = app.textFields.firstMatch
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.15)).tap()
        sleep(1)
        XCTAssertTrue(field.exists, "a tap above dropped the field")
        app.buttons["Cancel"].swipeDown(velocity: .fast)
        sleep(1)
        XCTAssertTrue(field.exists, "a swipe dropped the field")
        XCTAssertEqual("keep me", field.value as? String)
        // Cancel with nothing shared closes the sheet.
        app.buttons["Cancel"].tap()
        gone(field)
    }
}
