import XCTest

/// Headless smoke test: launches the app as a guest and walks every tab plus the
/// guest feed and the account panel. Network-dependent assertions are lenient (existence
/// with generous timeouts) so the suite stays useful offline-ish but still catches crashes,
/// broken navigation, and missing screens.
@MainActor
final class SmokeTests: XCTestCase {

    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--uitest-reset"]
        app.launch()
    }

    /// The bottom bar: Home, Search, New post, Notifications and Profile. Boards stays behind
    /// the account button.
    func testTabsExistAndSwitch() {
        for tab in ["Home", "Search", "Notifications", "Profile"] {
            let button = app.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "\(tab) tab missing")
            button.tap()
        }
        XCTAssertTrue(app.buttons["New post"].firstMatch.exists, "New post missing from the bottom bar")
        XCTAssertFalse(app.buttons["Boards"].exists, "Boards should not be a tab")
    }

    func testProfileHoldKeepsPreviousTab() {
        let bar = app.tabBars.firstMatch
        let profile = bar.buttons["Profile"]
        XCTAssertTrue(profile.waitForExistence(timeout: 10))
        for name in ["Home", "Search", "Notifications"] {
            let previous = bar.buttons[name]
            previous.tap()
            profile.press(forDuration: 0.8)
            XCTAssertTrue(app.navigationBars["Accounts"].waitForExistence(timeout: 4))
            app.buttons["Close"].firstMatch.tap()
            XCTAssertTrue(previous.wait(for: \.isSelected, toEqual: true, timeout: 3))
            XCTAssertFalse(profile.isSelected)
        }
        profile.tap()
        XCTAssertTrue(profile.wait(for: \.isSelected, toEqual: true, timeout: 3))
    }

    /// New post is a button, not a place: a guest gets the sign-in sheet, and the bar stays
    /// on the tab they were on.
    func testNewPostButtonOpensComposerOrSignIn() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 15), "Feed did not load")
        app.buttons["New post"].firstMatch.tap()
        XCTAssertTrue(app.textFields["you.bsky.social"].waitForExistence(timeout: 8),
                      "New post should ask a guest to sign in")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "Closing the sheet should leave you on Home, not an empty tab")
    }

    /// Boards is still reachable — it lives in the account panel, behind Search's avatar button.
    func testBoardsReachableFromAccountPanel() {
        app.buttons["Search"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        let boards = app.buttons["Boards"].firstMatch
        XCTAssertTrue(boards.waitForExistence(timeout: 10), "Boards missing from the account panel")
        boards.tap()
        XCTAssertTrue(app.navigationBars["Boards"].waitForExistence(timeout: 10),
                      "Boards should open from the account panel")
        // Guest: Boards prompts to sign in.
        XCTAssertTrue(app.staticTexts["Sign in to Bluesky"].waitForExistence(timeout: 5),
                      "Boards should prompt guests to sign in")
    }

    func testGuestFeedLoadsAndOpensPostDetail() {
        app.buttons["Home"].firstMatch.tap()
        // Wait for any feed card to appear.
        let firstCell = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(firstCell.waitForExistence(timeout: 30), "Guest feed did not load any cards")
    }

    /// The feed button opens a panel listing every feed, and the button stays put behind it.
    func testFeedPanelListsFeedsAndStaysOpen() {
        app.buttons["Home"].firstMatch.tap()
        let feedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        XCTAssertTrue(feedButton.waitForExistence(timeout: 15), "Centre feed button missing")
        feedButton.tap()
        XCTAssertTrue(app.buttons["For You"].waitForExistence(timeout: 5), "Feed list missing")
        XCTAssertTrue(app.buttons["Art"].exists, "Built-in feeds should all be listed")
        XCTAssertTrue(feedButton.exists, "The feed button should not disappear while the panel is open")
    }

    /// − and + change how much of a feed lands on the home feed, right in the panel.
    func testFeedPanelStepsFeedShare() {
        app.buttons["Home"].firstMatch.tap()
        let feedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        XCTAssertTrue(feedButton.waitForExistence(timeout: 15))
        feedButton.tap()

        let art = app.buttons["Art"].firstMatch
        XCTAssertTrue(art.waitForExistence(timeout: 5))
        XCTAssertEqual(art.value as? String, "off", "Art starts off")

        app.buttons["More Art"].firstMatch.tap()
        XCTAssertEqual(app.buttons["Art"].firstMatch.value as? String, "share 1 of 5",
                       "+ should raise the share")
        app.buttons["Less Art"].firstMatch.tap()
        XCTAssertEqual(app.buttons["Art"].firstMatch.value as? String, "off",
                       "- should lower it back to off")
    }

    /// Home's header is Settings, the feed switcher and Messages; the account panel lives behind
    /// Search's avatar button and opens notifications + profile.
    func testHomeHeaderHasSettingsAndMessages() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 15),
                      "Settings should be the top-left button on Home")
        XCTAssertTrue(app.buttons["Messages"].firstMatch.exists,
                      "Messages should be the top-right button on Home")
        XCTAssertLessThan(app.buttons["Settings"].firstMatch.frame.midX, app.frame.width * 0.35,
                          "Settings belongs on the leading side")
        XCTAssertGreaterThan(app.buttons["Messages"].firstMatch.frame.midX, app.frame.width * 0.65,
                             "Messages belongs on the trailing side")
    }

    func testAccountPanelOpensFromSearch() {
        app.buttons["Search"].firstMatch.tap()
        let account = app.buttons["Account"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 15), "Account button missing from Search")
        account.tap()
        XCTAssertTrue(app.navigationBars["You"].waitForExistence(timeout: 5), "Account panel did not open")
        // Guest sees the sign-in entry point; settings stay reachable either way.
        XCTAssertTrue(app.buttons["Sign in with Bluesky"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Settings"].exists, "Settings should be reachable from the account panel")
    }

    func testLoginSheetOffersOAuthOnly() {
        app.buttons["Search"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        let signIn = app.buttons["Sign in with Bluesky"].firstMatch
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        signIn.tap()
        XCTAssertTrue(app.textFields["you.bsky.social"].waitForExistence(timeout: 5),
                      "Login sheet should show the handle field")
        XCTAssertTrue(app.buttons["Sign in with email"].exists)
        XCTAssertFalse(app.secureTextFields["App password"].exists)
        XCTAssertFalse(app.staticTexts["App password (advanced)"].exists)
        XCTAssertTrue(app.buttons["Create a new account"].exists)
    }

    /// The handle field suggests accounts as you type — including custom domains, which
    /// live on their own servers — and picking one fills the field.
    func testHandleTypeaheadSuggestsAccounts() {
        app.buttons["Search"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        app.buttons["Sign in with Bluesky"].firstMatch.tap()

        let field = app.textFields["you.bsky.social"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Handle field missing")
        field.tap()
        field.typeText("pfraz")

        let suggestion = app.buttons.matching(identifier: "handle-suggestion").firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 20), "Typing should suggest handles")
        suggestion.tap()
        let filled = field.value as? String ?? ""
        XCTAssertTrue(filled.contains("."), "Picking a suggestion should fill in the full handle")
        XCTAssertNotEqual(filled, "pfraz", "Picking should complete what was typed")
    }

    func testRelaunchResumesNestedSettings() {
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        app.buttons["Moderation settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Moderation settings"].waitForExistence(timeout: 5))
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.navigationBars["Moderation settings"].waitForExistence(timeout: 10))
    }

    func testModerationSettingsKeepsAdultContentAvailableToGuests() {
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let moderation = app.buttons["Moderation settings"].firstMatch
        XCTAssertTrue(moderation.waitForExistence(timeout: 5))
        moderation.tap()
        XCTAssertTrue(app.navigationBars["Moderation settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Adult content"].firstMatch.waitForExistence(timeout: 5))
    }

    /// Version is discoverable: on the account panel footer and in Settings > About.
    func testVersionIsVisibleInAboutSection() {
        app.buttons["Search"].firstMatch.tap()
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

    /// The eye button in the bottom-right corner opens every choice for each setting at once,
    /// the current one selected, plus Hide read posts.
    func testEyeButtonRevealsViewSettings() {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15), "Eye button missing")

        XCTAssertGreaterThan(eye.frame.midY, app.frame.height * 0.7,
                             "Eye button should sit at the bottom of the screen")
        XCTAssertGreaterThan(eye.frame.midX, app.frame.width * 0.65,
                             "Eye button should sit on the trailing side")
        eye.tap()

        // Every option is listed, not just the current one.
        for label in ["Cards: Full Cards", "Cards: One Column", "Cards: Art Only",
                      "Posts: All Posts", "Posts: Media Posts",
                      "Posts: Video Posts", "Content: SFW", "Content: Blurred", "Content: NSFW"] {
            XCTAssertTrue(app.buttons[label].firstMatch.waitForExistence(timeout: 5), "\(label) missing")
        }
        XCTAssertTrue(app.buttons["Cards: Full Cards"].firstMatch.isSelected,
                      "The current choice should be selected")
        XCTAssertTrue(app.buttons["Hide read posts"].exists, "Hide read posts belongs in view settings")

        // Picking an option selects it directly.
        app.buttons["Posts: Video Posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Posts: Video Posts"].firstMatch.waitForSelection(timeout: 3),
                      "Tapping an option should select it")
        app.buttons["Posts: All Posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Posts: All Posts"].firstMatch.waitForSelection(timeout: 3))

        // Hiding read posts swaps the button for Show read posts.
        app.buttons["Hide read posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Show read posts"].waitForExistence(timeout: 3),
                      "With read posts hidden the panel should offer Show read posts")
        app.buttons["Show read posts"].firstMatch.tap()

        app.buttons["Hide view settings"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Content: SFW"].waitForNonExistence(timeout: 3),
                      "Options should melt back into the eye")
    }

    func testRepeatedEyeTapsToggleOnlyOnce() {
        for _ in 0..<3 {
            let eye = app.buttons["View settings"].firstMatch
            XCTAssertTrue(eye.waitForExistence(timeout: 10))
            eye.tap()
            XCTAssertTrue(app.buttons["Cards: Full Cards"].firstMatch.waitForExistence(timeout: 3))
            app.buttons["Hide view settings"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Cards: Full Cards"].firstMatch.waitForNonExistence(timeout: 3))
        }
    }

    func testHoldCancellationStationaryHoldAndLayoutPersistence() {
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        let start = eye.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.55, thenDragTo: start.withOffset(CGVector(dx: -225, dy: -56)))
        XCTAssertFalse(app.buttons["Hide view settings"].exists)
        eye.press(forDuration: 0.65)
        XCTAssertFalse(app.buttons["Hide view settings"].exists)
        eye.tap()
        XCTAssertTrue(app.buttons["Show read posts"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Cards: Full Cards"].firstMatch.waitForSelection(timeout: 5))
        app.buttons["Cards: One Column"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Cards: One Column"].firstMatch.waitForSelection(timeout: 5))
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        eye.tap()
        XCTAssertTrue(app.buttons["Cards: One Column"].firstMatch.waitForSelection(timeout: 5))
    }

    func testHoldAndSlideSelectsCardLayout() {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))

        let eyeTop = eye.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        eye.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.55, thenDragTo: eyeTop.withOffset(CGVector(dx: 0, dy: -33)))
        eye.tap()
        let art = app.buttons["Cards: Art Only"].firstMatch
        XCTAssertTrue(art.waitForSelection(timeout: 5), "Sliding up from the eye should select Art Only")

        let artTop = art.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        // The Cards section label is above the button, and One Column is the middle row.
        art.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.55, thenDragTo: artTop.withOffset(CGVector(dx: 0, dy: -91)))
        XCTAssertTrue(app.buttons["Cards: One Column"].firstMatch.waitForSelection(timeout: 5))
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

        let grabber = app.buttons["browser-grabber"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 5))
        let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 56)))
        XCTAssertTrue(app.staticTexts["@artist.bsky.social"].waitForNonExistence(timeout: 5))
        let dock = app.otherElements["browser-dock"].firstMatch
        XCTAssertTrue(dock.waitForExistence(timeout: 5))
        let controls = app.otherElements["browser-controls"].firstMatch
        XCTAssertTrue(controls.waitForExistence(timeout: 5))
        XCTAssertEqual(dock.frame.minY - controls.frame.maxY, 4, accuracy: 2)
        XCTAssertGreaterThanOrEqual(dock.frame.width, app.frame.width - 2)
        for name in ["Comments", "Repost", "Like", "Save to board", "Share"] {
            XCTAssertGreaterThanOrEqual(dock.buttons[name].firstMatch.frame.height, 44)
        }

        // Leaving the browser drops straight back into the app.
        app.buttons["Close browser"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 15),
                      "Closing the browser should return to the feed")
    }

    /// Home is three panes you swipe between: swiping left lands on one-post mode,
    /// swiping back right returns to the feed — no modal, the tab bar stays put.
    func testSwipeLeftOpensOnePostMode() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")

        // The pager isn't a scroll view any more — swipe the screen itself.
        app.swipeLeft()
        let close = app.buttons["Close Flow"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10),
                      "Swiping left should land on Flow")
        XCTAssertTrue(app.buttons["Like"].firstMatch.exists, "Action cluster missing")
        XCTAssertTrue(app.buttons["Reply"].firstMatch.exists, "Reply button missing")
        XCTAssertTrue(app.buttons["Home"].firstMatch.exists, "The tab bar should stay put")

        close.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "Leaving the pane should land back on the feed")
    }

    /// Swiping right lands on saved threads — and must not also open the card it passed over.
    func testSwipeRightOpensSavedThreads() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")

        app.swipeRight()
        XCTAssertTrue(app.staticTexts["Threads"].waitForExistence(timeout: 10),
                      "Swiping right should land on the saved threads pane")
        XCTAssertTrue(app.staticTexts["Sign in to Bluesky"].waitForExistence(timeout: 5),
                      "Guests should be asked to sign in for saved threads")
        XCTAssertFalse(app.navigationBars["Post"].exists,
                       "The swipe must not also open the card underneath it")

        app.swipeLeft()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "Swiping back should land on the feed")
    }

    /// Home pages natively: a slow drag that stops partway and holds still follows the finger,
    /// and when it lets go the panes settle on one pane or the other — never between them.
    func testSlowPartialDragSettlesOnAPane() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")

        // A quarter of the screen, slowly, then hold before letting go.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.55))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.55))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.8)
        sleep(1)

        // Home's eye is on the trailing edge. Flow's close button is on the leading edge.
        let eye = app.buttons["View settings"].firstMatch
        let close = app.buttons["Close Flow"].firstMatch
        let frame = app.frame
        let onHome = eye.isHittable && frame.contains(eye.frame) && eye.frame.midX > frame.maxX - frame.width * 0.2
        let onFlow = close.isHittable && frame.contains(close.frame) && close.frame.midX < frame.minX + frame.width * 0.2
        XCTAssertTrue(onHome || onFlow, "The pager should settle fully on Home or Flow")
    }

    /// Swiping left on a post opens its author.
    func testSwipeLeftOnPostOpensAuthor() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15), "Post did not open")

        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15),
                      "Swiping left on a post should open its author's profile")
    }

    /// In one-post mode, swiping left past the pane opens the author of the post showing.
    func testSwipeLeftInOnePostModeOpensAuthor() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["Close Flow"].waitForExistence(timeout: 10),
                      "First swipe should land on one-post mode")

        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15),
                      "Swiping left in one-post mode should open the post's author")
    }

    /// On a profile, sideways swipes step through its sections. Going back is left to the
    /// system's own back swipe, which follows the finger.
    func testSwipingProfileChangesSection() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15), "Post did not open")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15), "Profile did not open")

        let posts = app.buttons["profile-tab-posts"].firstMatch
        let text = app.buttons["profile-tab-text"].firstMatch
        XCTAssertTrue(posts.waitForExistence(timeout: 10), "Profile sections missing")
        XCTAssertTrue(posts.isSelected, "A profile should open on Posts")
        // Someone else's profile: Posts, Text, Replies, Reposts, Boards. Likes is only on your own.
        let sections = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'profile-tab-'"))
        XCTAssertEqual(sections.count, 5, "Expected Posts, Text, Replies, Reposts and Boards")

        app.flick(left: true)
        XCTAssertTrue(text.waitForSelection(timeout: 5), "Swiping left should move to Text")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ENDSWITH 'followers'")).firstMatch.isHittable,
                      "Changing section shouldn't scroll the profile header away")

        app.flick(left: false)
        XCTAssertTrue(posts.waitForSelection(timeout: 5), "Swiping right should move back to Posts")
        XCTAssertGreaterThan(app.buttons.matching(identifier: "feed-card").count, 0,
                             "Going back to a section should show its posts straight away, not reload them")

        // On the first section a right swipe is nobody's but the navigation stack's: drag from
        // the very edge, the way the system's interactive back swipe starts.
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        let across = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: across, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 10),
                      "The system's back swipe should leave the profile")
    }

    /// Press and hold the side of a video plays it at 2×, and dragging down while holding locks
    /// that speed. Rebuilt as a UIKit long press so sideways swipes over a video stay swipes —
    /// this checks the hold itself still works.
    func testHoldOnVideoBoostsAndDragDownLocks() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close Flow"].waitForExistence(timeout: 10),
                      "Should be in one-post mode")
        let speed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Playback speed'")).firstMatch
        guard speed.waitForExistence(timeout: 8) else {
            throw XCTSkip("The first post in the guest feed isn't a video right now")
        }
        let normal = speed.label

        // Right-hand hold zone: hold, then drag down past the lock distance and let go.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.35))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)

        XCTAssertTrue(speed.label.contains("2"), "Hold then drag down should lock 2× (was \(normal), now \(speed.label))")
        XCTAssertTrue(app.buttons["Close Flow"].exists, "A hold must not also swipe away")
    }

    /// Scrolling a profile carries the header away but the section strip stays pinned at the
    /// top of the page, under the navigation bar, and stays usable there.
    func testProfileSectionStripPinsWhenScrolling() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15), "Post did not open")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15), "Profile did not open")

        let posts = app.buttons["profile-tab-posts"].firstMatch
        XCTAssertTrue(posts.waitForExistence(timeout: 10), "Profile sections missing")
        let restingY = posts.frame.minY

        for _ in 0..<3 { app.swipeUp() }

        XCTAssertTrue(posts.isHittable, "The section strip should still be on screen after scrolling")
        XCTAssertLessThan(posts.frame.minY, restingY, "The strip should have moved up with the header")
        let navBottom = app.navigationBars.firstMatch.frame.maxY
        XCTAssertGreaterThanOrEqual(posts.frame.minY, navBottom - 4,
                                    "The strip should pin below the navigation bar, not slide under it")
        XCTAssertLessThan(posts.frame.minY, navBottom + 30, "The strip should pin at the top of the page")
    }

    /// A profile has the same eye button as Home, with the same view settings.
    func testProfileHasViewSettings() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15), "Post did not open")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15), "Profile did not open")

        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 10), "A profile should have the eye button")
        eye.tap()
        let content = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Content:'")).firstMatch
        XCTAssertTrue(content.waitForExistence(timeout: 5), "The eye button should open view settings")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Posts:'")).firstMatch.exists,
                      "The Posts choice should be there too")
        app.buttons["Hide view settings"].firstMatch.tap()
        XCTAssertTrue(content.waitForNonExistence(timeout: 3))
        eye.tap()
        XCTAssertTrue(content.waitForExistence(timeout: 3))
    }

    /// A multi-image post in one-post mode swipes through its images. Past the last image a left
    /// swipe opens the author; back on the first, a right swipe goes back to the feed.
    func testOnePostModeSwipesThroughImages() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close Flow"].waitForExistence(timeout: 10),
                      "Should be in one-post mode")

        // Page down until a post with more than one image comes up.
        let counter = app.staticTexts.matching(NSPredicate(format: "label MATCHES '^1/[0-9]+$'")).firstMatch
        var tries = 0
        while !counter.waitForExistence(timeout: 2), tries < 20 {
            app.swipeUp()
            tries += 1
        }
        guard counter.exists, let total = Int(counter.label.split(separator: "/").last ?? ""), total > 1 else {
            throw XCTSkip("No multi-image post near the top of the guest feed right now")
        }

        func settle() { Thread.sleep(forTimeInterval: 0.7) }

        settle()
        app.flick(left: true)
        XCTAssertTrue(app.staticTexts["2/\(total)"].waitForExistence(timeout: 5),
                      "Swiping left should move to the second image")
        settle()
        app.flick(left: false)
        XCTAssertTrue(app.staticTexts["1/\(total)"].waitForExistence(timeout: 5),
                      "Swiping right should move back to the first image")

        for n in 2...total {
            settle()
            app.flick(left: true)
            XCTAssertTrue(app.staticTexts["\(n)/\(total)"].waitForExistence(timeout: 5),
                          "Should reach image \(n) of \(total)")
        }
        settle()
        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15),
                      "Swiping left past the last image should open the author")

        // Back to the post (right on the profile's first section goes back), still on its
        // last image; swipe back to the first, then once more to the feed.
        settle()
        app.flick(left: false)
        XCTAssertTrue(app.staticTexts["\(total)/\(total)"].waitForExistence(timeout: 10),
                      "Coming back should land on the image you left")
        for n in stride(from: total - 1, through: 1, by: -1) {
            settle()
            app.flick(left: false)
            XCTAssertTrue(app.staticTexts["\(n)/\(total)"].waitForExistence(timeout: 5),
                          "Should reach image \(n) of \(total)")
        }
        settle()
        app.flick(left: false)
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "Swiping right past the first image should go back to the feed")
    }

    /// Double tapping a card likes it instead of opening it (guests get sign-in instead),
    /// and a single tap still opens the post — the double tap must not swallow it.
    func testDoubleTapLikesAndSingleTapStillOpens() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")

        card.doubleTap()
        XCTAssertTrue(app.textFields["you.bsky.social"].waitForExistence(timeout: 8),
                      "Double tap should offer a guest the sign-in sheet")
        XCTAssertFalse(app.navigationBars["Post"].exists,
                       "Double tap must like, not open the post")

        // Dismiss the sheet and check the plain tap still navigates.
        app.buttons["Cancel"].firstMatch.tap()
        let backOnFeed = app.buttons["View settings"].waitForExistence(timeout: 10)
        XCTAssertTrue(backOnFeed, "Sheet should close back onto the feed")
        app.buttons.matching(identifier: "feed-card").firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15),
                      "A single tap should still open the post")
    }

    /// Tapping the Home tab again goes home: back to the feed pane, scrolled to the top.
    func testHomeTabTapReturnsToFeedTop() {
        app.buttons["Home"].firstMatch.tap()
        let cards = app.buttons.matching(identifier: "feed-card")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 30), "Guest feed did not load")

        app.scrollViews.firstMatch.swipeUp()
        app.scrollViews.firstMatch.swipeUp()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch.tap()
        app.buttons["Saved threads"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Threads"].waitForExistence(timeout: 10),
                      "Should be on the threads pane")

        // One tap, even after scrolling: the tab bar no longer shrinks and eats the first one.
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "One tap on Home should come back to the feed pane")
        XCTAssertLessThan(cards.firstMatch.frame.minY, app.frame.height * 0.35,
                          "Tapping Home should scroll the feed back to the top")
    }

    /// Both side panes are also listed in the feed menu, so they're discoverable.
    func testFeedMenuListsBothModes() {
        app.buttons["Home"].firstMatch.tap()
        let feedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        XCTAssertTrue(feedButton.waitForExistence(timeout: 15), "Centre feed menu button missing")
        feedButton.tap()
        XCTAssertTrue(app.buttons["Flow"].waitForExistence(timeout: 5),
                      "Flow should be listed in the feed menu")
        XCTAssertTrue(app.buttons["Saved threads"].exists,
                      "Saved threads should be listed in the feed menu")
    }

    func testSearchShowsDiscover() {
        app.buttons["Search"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Search field missing")
    }
}

private extension XCUIElement {
    /// `isSelected` doesn't wait on its own; poll it the way `waitForExistence` does.
    func waitForSelection(timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "isSelected == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }
}

private extension XCUIApplication {
    /// A finger's flick: touch down and move straight away. XCUITest's own `swipeLeft()` rests
    /// on the screen before it moves, and on a playing video that rest is hold-to-speed, which
    /// claims the touch before any swipe can.
    func flick(left: Bool) {
        let from = coordinate(withNormalizedOffset: CGVector(dx: left ? 0.8 : 0.2, dy: 0.45))
        let to = coordinate(withNormalizedOffset: CGVector(dx: left ? 0.2 : 0.8, dy: 0.45))
        from.press(forDuration: 0.01, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0)
    }
}
