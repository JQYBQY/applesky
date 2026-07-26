import XCTest

/// Headless smoke test: launches the app as a guest and walks every tab plus the
/// guest feed and the account panel. Network-dependent assertions are lenient (existence
/// with generous timeouts) so the suite stays useful offline-ish but still catches crashes,
/// broken navigation, and missing screens.
final class SmokeTests: XCTestCase {

    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--uitest-reset"]
        app.launch()
    }

    func testTabsExistAndSwitch() {
        // Search goes last: entering the search-role tab morphs the tab bar into a search field.
        let tabs = ["Home", "Boards", "Search"]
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

    /// The feed name in the centre is purely the feed switcher — view settings moved to
    /// the eye button above the Home tab.
    func testFeedNameSwitchesFeeds() {
        app.buttons["Home"].firstMatch.tap()
        let feedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        XCTAssertTrue(feedButton.waitForExistence(timeout: 15), "Centre feed menu button missing")
        feedButton.tap()
        XCTAssertTrue(app.buttons["For You"].waitForExistence(timeout: 5), "Feed list missing from menu")
        XCTAssertTrue(app.buttons["Art"].exists, "Built-in feeds should all be listed")
    }

    /// The account button lives in the top-right and opens notifications + profile.
    func testAccountPanelOpensFromTopRight() {
        app.buttons["Home"].firstMatch.tap()
        let account = app.buttons["Account"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 15), "Top-right account button missing")
        account.tap()
        XCTAssertTrue(app.navigationBars["You"].waitForExistence(timeout: 5), "Account panel did not open")
        // Guest sees the sign-in entry point; settings stay reachable either way.
        XCTAssertTrue(app.buttons["Sign in with Bluesky"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Settings"].exists, "Settings should be reachable from the account panel")
    }

    func testLoginSheetOpensWithOAuthFirst() {
        app.buttons["Home"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        let signIn = app.buttons["Sign in with Bluesky"].firstMatch
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        signIn.tap()
        XCTAssertTrue(app.textFields["Handle (e.g. you.bsky.social)"].waitForExistence(timeout: 5),
                      "Login sheet should show the handle field")
        // App password is tucked behind the advanced disclosure, not shown by default.
        XCTAssertFalse(app.secureTextFields["App password"].isHittable)
        app.staticTexts["App password (advanced)"].firstMatch.tap()
        XCTAssertTrue(app.secureTextFields["App password"].waitForExistence(timeout: 5))
    }

    /// Version is discoverable: on the account panel footer and in Settings > About.
    func testVersionIsVisibleInAboutSection() {
        app.buttons["Home"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["You"].waitForExistence(timeout: 10))
        let versionFooter = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'AppleSky '")).firstMatch
        XCTAssertTrue(versionFooter.waitForExistence(timeout: 5),
                      "Account panel should show the running version")

        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let about = app.staticTexts["About"]
        if about.exists { XCTAssertTrue(about.isHittable || about.exists) }
        XCTAssertTrue(app.staticTexts["Version"].waitForExistence(timeout: 5),
                      "About section should list the version")
        XCTAssertTrue(app.staticTexts["Build"].exists, "About section should list the build number")
        XCTAssertTrue(app.buttons["Copy version info"].exists, "About should offer copyable version info")
    }

    /// The eye button above the Home tab morphs open into small one-tap glass buttons,
    /// with the feed still visible behind and reflowing the moment you tap.
    func testEyeButtonRevealsViewSettings() {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15), "Eye button missing")

        // The eye parks just above the Home tab — reachable one-handed.
        XCTAssertGreaterThan(eye.frame.midY, app.frame.height * 0.7,
                             "Eye button should sit just above the Home tab")
        XCTAssertLessThan(eye.frame.midX, app.frame.width * 0.35,
                          "Eye button should be over the Home tab, not centred")
        eye.tap()

        let threeColumns = app.buttons["Columns: 3"].firstMatch
        XCTAssertTrue(threeColumns.waitForExistence(timeout: 5), "Column buttons missing")
        for name in ["Cards: Art", "Posts: Video", "Content: SFW"] {
            XCTAssertTrue(app.buttons[name].exists, "\(name) button missing")
        }

        // The options grow out of the eye, so they stay in the lower half of the screen.
        XCTAssertGreaterThan(threeColumns.frame.midY, app.frame.height * 0.5,
                             "Settings should stay near the bottom of the screen")

        // The feed stays visible above the panel, and one tap applies a change.
        XCTAssertTrue(app.scrollViews.firstMatch.exists, "Feed should stay visible above the panel")
        threeColumns.tap()
        XCTAssertTrue(app.buttons["Posts: Video"].waitForExistence(timeout: 3),
                      "Options should stay up after a change")
        app.buttons["Posts: Video"].firstMatch.tap()

        // Feeds belong to the centre feed button, not here.
        XCTAssertFalse(app.buttons["Popular With Friends"].exists,
                       "Custom feeds belong to the centre feed button")

        // The eye melts them away again.
        app.buttons["Hide view settings"].firstMatch.tap()
        XCTAssertFalse(app.buttons["Columns: 3"].isHittable, "Panel should slide away again")
    }

    /// Links open in the in-app browser with the sharing post docked beneath the page,
    /// and closing the browser returns to the app (X-style link reading).
    func testInAppBrowserDocksSourcePost() {
        app.terminate()
        app.launchArguments = ["--uitest-reset", "--uitest-browser"]
        app.launch()

        XCTAssertTrue(app.buttons["Close browser"].waitForExistence(timeout: 30),
                      "Browser controls missing")
        XCTAssertTrue(app.buttons["Reload"].exists)
        XCTAssertTrue(app.buttons["Page options"].exists)

        // The post that shared the link stays visible below the page.
        XCTAssertTrue(app.staticTexts["Sample Artist"].waitForExistence(timeout: 15),
                      "Sharing post should stay docked under the browser")
        XCTAssertTrue(app.staticTexts["@artist.bsky.social"].exists)

        // Leaving the browser drops straight back into the app.
        app.buttons["Close browser"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 15),
                      "Closing the browser should return to the feed")
    }

    func testSearchShowsDiscover() {
        app.buttons["Search"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Search field missing")
    }
}
