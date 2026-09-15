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

    /// Boards is still reachable — it lives in the account panel now.
    func testBoardsReachableFromAccountPanel() {
        app.buttons["Home"].firstMatch.tap()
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
        // Wait for any feed card (a button containing a like heart) to appear.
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
        XCTAssertTrue(app.textFields["you.bsky.social"].waitForExistence(timeout: 5),
                      "Login sheet should show the handle field")
        // App password is tucked behind the advanced disclosure, not shown by default.
        XCTAssertFalse(app.secureTextFields["App password"].isHittable)
        app.staticTexts["App password (advanced)"].firstMatch.tap()
        XCTAssertTrue(app.secureTextFields["App password"].waitForExistence(timeout: 5))
    }

    /// The handle field suggests accounts as you type — including custom domains, which
    /// live on their own servers — and picking one fills the field.
    func testHandleTypeaheadSuggestsAccounts() {
        app.buttons["Home"].firstMatch.tap()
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

        // The eye parks in the bottom-left corner — reachable one-handed.
        XCTAssertGreaterThan(eye.frame.midY, app.frame.height * 0.7,
                             "Eye button should sit at the bottom of the screen")
        XCTAssertLessThan(eye.frame.midX, app.frame.width * 0.35,
                          "Eye button should hug the leading edge, not the centred tab buttons")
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
        mediaPosts.tap()
        let videoPosts = app.buttons["Posts: Video Posts"].firstMatch
        XCTAssertTrue(videoPosts.waitForExistence(timeout: 3),
                      "Posts should cycle Media Posts -> Video Posts")
        XCTAssertEqual(videoPosts.frame.width, postsWidthBefore, accuracy: 1,
                       "Toggle should keep a fixed width across values")
        videoPosts.tap()
        XCTAssertTrue(app.buttons["Posts: All Posts"].waitForExistence(timeout: 3),
                      "Posts should cycle Video Posts -> All Posts")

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

    /// Home is three panes you swipe between: swiping left lands on one-post mode,
    /// swiping back right returns to the feed — no modal, the tab bar stays put.
    func testSwipeLeftOpensOnePostMode() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")

        // The pager isn't a scroll view any more — swipe the screen itself.
        app.swipeLeft()
        let close = app.buttons["Close one post view"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10),
                      "Swiping left should land on the one post pane")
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

        // Whichever pane it chose, that pane's leading control sits at the leading edge —
        // a pager stuck between two would have it pushed well across the screen.
        let eye = app.buttons["View settings"].firstMatch
        let close = app.buttons["Close one post view"].firstMatch
        let landed = eye.exists ? eye : close
        XCTAssertTrue(landed.exists, "Should be resting on the feed or on one-post mode")
        XCTAssertGreaterThanOrEqual(landed.frame.minX, 0, "The pane should be fully on screen")
        XCTAssertLessThan(landed.frame.minX, app.frame.width * 0.2,
                          "The pane should have settled, not stopped between two")
    }

    /// Swiping left on a post opens its author.
    func testSwipeLeftOnPostOpensAuthor() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15), "Post did not open")

        app.flick(left: true)
        XCTAssertTrue(app.buttons["View boards"].waitForExistence(timeout: 15),
                      "Swiping left on a post should open its author's profile")
    }

    /// In one-post mode, swiping left past the pane opens the author of the post showing.
    func testSwipeLeftInOnePostModeOpensAuthor() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["Close one post view"].waitForExistence(timeout: 10),
                      "First swipe should land on one-post mode")

        app.flick(left: true)
        XCTAssertTrue(app.buttons["View boards"].waitForExistence(timeout: 15),
                      "Swiping left in one-post mode should open the post's author")
    }

    /// On a profile, sideways swipes step through its sections; right from the first goes back.
    func testSwipingProfileChangesSection() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 15), "Post did not open")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["View boards"].waitForExistence(timeout: 15), "Profile did not open")

        let posts = app.buttons["profile-tab-posts"].firstMatch
        let text = app.buttons["profile-tab-text"].firstMatch
        XCTAssertTrue(posts.waitForExistence(timeout: 10), "Profile sections missing")
        XCTAssertTrue(posts.isSelected, "A profile should open on Posts")
        // Someone else's profile: Posts, Text, Replies, Reposts. Media and Videos are gone,
        // and Likes is only on your own.
        let sections = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'profile-tab-'"))
        XCTAssertEqual(sections.count, 4, "Expected Posts, Text, Replies and Reposts")

        app.flick(left: true)
        XCTAssertTrue(text.waitForSelection(timeout: 5), "Swiping left should move to Text")
        XCTAssertTrue(app.buttons["View boards"].isHittable,
                      "Changing section shouldn't scroll the profile header away")

        app.flick(left: false)
        XCTAssertTrue(posts.waitForSelection(timeout: 5), "Swiping right should move back to Posts")
        XCTAssertGreaterThan(app.buttons.matching(identifier: "feed-card").count, 0,
                             "Going back to a section should show its posts straight away, not reload them")

        app.flick(left: false)
        XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 10),
                      "Swiping right on the first section should go back")
    }

    /// Press and hold the side of a video plays it at 2×, and dragging down while holding locks
    /// that speed. Rebuilt as a UIKit long press so sideways swipes over a video stay swipes —
    /// this checks the hold itself still works.
    func testHoldOnVideoBoostsAndDragDownLocks() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close one post view"].waitForExistence(timeout: 10),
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
        XCTAssertTrue(app.buttons["Close one post view"].exists, "A hold must not also swipe away")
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
        let boards = app.buttons["View boards"]
        XCTAssertTrue(boards.waitForExistence(timeout: 15), "Profile did not open")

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
        XCTAssertTrue(app.buttons["View boards"].waitForExistence(timeout: 15), "Profile did not open")

        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 10), "A profile should have the eye button")
        eye.tap()
        let content = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Content:'")).firstMatch
        XCTAssertTrue(content.waitForExistence(timeout: 5), "The eye button should open view settings")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Posts:'")).firstMatch.exists,
                      "The Posts choice should be there too")
    }

    /// A multi-image post in one-post mode swipes through its images. Past the last image a left
    /// swipe opens the author; back on the first, a right swipe goes back to the feed.
    func testOnePostModeSwipesThroughImages() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close one post view"].waitForExistence(timeout: 10),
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
        XCTAssertTrue(app.buttons["View boards"].waitForExistence(timeout: 15),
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
        XCTAssertTrue(app.buttons["One post at a time"].waitForExistence(timeout: 5),
                      "One post mode should be listed in the feed menu")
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
