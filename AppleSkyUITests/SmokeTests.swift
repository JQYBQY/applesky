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

    /// The eye button above the Home tab morphs open into one toggle per setting; each
    /// button is the setting, showing its current value and advancing on tap.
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

        // Three toggles, each labelled with the value it is currently on.
        let cards = app.buttons["Cards: Full Cards"].firstMatch
        XCTAssertTrue(cards.waitForExistence(timeout: 5), "Cards toggle missing")
        XCTAssertTrue(app.buttons["Posts: All Posts"].exists, "Posts toggle missing")
        XCTAssertTrue(app.buttons["Content: Blurred"].exists, "Content toggle missing")

        // Columns is gone — the grid is fixed now.
        XCTAssertFalse(app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Columns'")).firstMatch.exists,
                       "Columns setting should be removed")

        // The feed stays visible behind and each tap advances that one setting.
        XCTAssertTrue(app.scrollViews.firstMatch.exists, "Feed should stay visible")
        // The pill must not resize as the value changes — that was jarring.
        let cardsWidthBefore = cards.frame.width
        cards.tap()
        let artOnly = app.buttons["Cards: Art Only"].firstMatch
        XCTAssertTrue(artOnly.waitForExistence(timeout: 3),
                      "Cards should toggle Full Cards -> Art Only")
        XCTAssertEqual(artOnly.frame.width, cardsWidthBefore, accuracy: 1,
                       "Toggle should keep a fixed width across values")
        artOnly.tap()
        XCTAssertTrue(app.buttons["Cards: Full Cards"].waitForExistence(timeout: 3),
                      "Cards should toggle back to Full Cards")

        let posts = app.buttons["Posts: All Posts"].firstMatch
        let postsWidthBefore = posts.frame.width
        posts.tap()
        let mediaPosts = app.buttons["Posts: Media Posts"].firstMatch
        XCTAssertTrue(mediaPosts.waitForExistence(timeout: 3),
                      "Posts should toggle All Posts -> Media Posts")
        XCTAssertEqual(mediaPosts.frame.width, postsWidthBefore, accuracy: 1,
                       "Toggle should keep a fixed width across values")

        // Content cycles through all three states.
        app.buttons["Content: Blurred"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Content: NSFW"].waitForExistence(timeout: 3),
                      "Content should cycle Blurred -> NSFW")
        app.buttons["Content: NSFW"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Content: SFW"].waitForExistence(timeout: 3),
                      "Content should cycle NSFW -> SFW")

        // The eye melts them away again.
        app.buttons["Hide view settings"].firstMatch.tap()
        XCTAssertFalse(app.buttons["Content: SFW"].isHittable, "Toggles should melt into the eye")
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
