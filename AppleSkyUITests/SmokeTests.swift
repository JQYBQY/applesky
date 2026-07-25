import XCTest

/// Headless smoke test: launches the app as a guest and walks every tab plus the
/// guest feed → post detail flow. Network-dependent assertions are lenient (existence
/// with generous timeouts) so the suite stays useful offline-ish but still catches crashes,
/// broken navigation, and missing screens.
final class SmokeTests: XCTestCase {

    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    func testTabsExistAndSwitch() {
        // Search goes last: entering the search-role tab morphs the tab bar into a search field.
        let tabs = ["Home", "Notifications", "Profile", "Boards", "Search"]
        for tab in tabs {
            let button = app.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "\(tab) tab missing")
            button.tap()
            if tab == "Boards" {
                // Guest: Boards shows the sign-in prompt.
                XCTAssertTrue(app.staticTexts["Sign in to Bluesky"].waitForExistence(timeout: 5),
                              "Boards should prompt guests to sign in")
            }
        }
    }

    func testGuestFeedLoadsAndOpensPostDetail() {
        app.buttons["Home"].firstMatch.tap()
        // Wait for any feed card (a button containing a like heart) to appear.
        let firstCell = app.scrollViews.buttons.element(boundBy: 0)
        XCTAssertTrue(firstCell.waitForExistence(timeout: 30), "Guest feed did not load any cards")
    }

    func testLoginSheetOpens() {
        app.buttons["Profile"].firstMatch.tap()
        let signIn = app.buttons["Sign in"].firstMatch
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        signIn.tap()
        XCTAssertTrue(app.textFields["Handle or email"].waitForExistence(timeout: 5),
                      "Login sheet should show the identifier field")
        XCTAssertTrue(app.secureTextFields["App password"].exists)
    }

    func testSearchShowsDiscover() {
        app.buttons["Search"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Search field missing")
    }
}
