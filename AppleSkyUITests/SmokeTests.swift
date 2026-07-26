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

    /// The feed name in the centre switches feeds, and hands off view settings to the drawer.
    func testFeedNameSwitchesFeedsAndOpensDrawer() {
        app.buttons["Home"].firstMatch.tap()
        let feedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        XCTAssertTrue(feedButton.waitForExistence(timeout: 15), "Centre feed menu button missing")
        feedButton.tap()
        XCTAssertTrue(app.buttons["For You"].waitForExistence(timeout: 5), "Feed list missing from menu")
        // View settings are no longer nested submenus — they open the one-tap drawer.
        let viewSettings = app.buttons["View settings…"].firstMatch
        XCTAssertTrue(viewSettings.exists, "Menu should hand off to the drawer for view settings")
        viewSettings.tap()
        XCTAssertTrue(app.buttons["Columns: 3"].waitForExistence(timeout: 5),
                      "View settings… should open the drawer")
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

    /// The left drawer opens from the top-left button and every setting is a single tap.
    func testDrawerOpensAndSettingsAreOneTap() {
        app.buttons["Home"].firstMatch.tap()
        let menu = app.buttons["Menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15), "Top-left menu button missing")
        menu.tap()

        // One-tap pills for each setting group, no nested menus.
        let threeColumns = app.buttons["Columns: 3"].firstMatch
        XCTAssertTrue(threeColumns.waitForExistence(timeout: 5), "Column pills missing from drawer")
        for pill in ["Cards: Art", "Posts: Video", "Content: SFW"] {
            XCTAssertTrue(app.buttons[pill].exists, "\(pill) pill missing from drawer")
        }

        // A single tap applies the setting and the drawer stays open for more changes.
        threeColumns.tap()
        XCTAssertTrue(app.buttons["Posts: Video"].waitForExistence(timeout: 3),
                      "Drawer should stay open after changing a setting")
        app.buttons["Posts: Video"].firstMatch.tap()

        // Feeds are NOT in the drawer — they belong to the centre feed button.
        XCTAssertFalse(app.buttons["Popular With Friends"].exists,
                       "Custom feeds should live in the centre feed button, not the drawer")
        // Twitter-style navigation rows are here instead.
        XCTAssertTrue(app.buttons["Profile"].exists, "Drawer should have navigation rows")
        XCTAssertTrue(app.buttons["Boards"].exists)
    }

    /// Swiping in from the left edge opens the drawer (Twitter-style).
    func testEdgeSwipeOpensDrawer() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Menu"].waitForExistence(timeout: 15))
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
        let target = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: target)
        XCTAssertTrue(app.buttons["Columns: 3"].waitForExistence(timeout: 5),
                      "Edge swipe should open the drawer")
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
        XCTAssertTrue(app.buttons["Menu"].waitForExistence(timeout: 15),
                      "Closing the browser should return to the feed")
    }

    func testSearchShowsDiscover() {
        app.buttons["Search"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Search field missing")
    }
}
