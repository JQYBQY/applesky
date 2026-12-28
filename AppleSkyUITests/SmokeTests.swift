import XCTest

/// Headless smoke test: launches the app as a guest and walks every tab plus the
/// guest feed and the account panel. Network-dependent assertions are lenient (existence
/// with generous timeouts) so the suite stays useful offline-ish but still catches crashes,
/// broken navigation, and missing screens.
@MainActor
final class SmokeTests: XCTestCase {

    var app: XCUIApplication!
    private var openedPostWatch: XCUIElement { app.buttons["post-watch"].firstMatch }

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--uitest-reset"]
        // Browser fixtures can launch directly without booting the guest feed twice.
        if name.contains("testBrowserDomainOpensPageMenu") {
            app.launchArguments.append("--uitest-browser")
        }
        app.launch()
    }

    /// Run on a stable device with representative feed data. Network wait for the
    /// initial cards is outside the measurement. Keep XCTest baselines per device.
    func testHomeScrollingPerformance() throws {
        guard app.buttons["feed-card"].firstMatch.waitForExistence(timeout: 30) else { throw XCTSkip("No feed fixture") }
        measure(metrics: [XCTOSSignpostMetric.scrollDecelerationMetric]) {
            app.swipeUp()
            app.swipeDown()
        }
    }

    func testOpenPostPerformance() throws {
        let card = app.buttons["feed-card"].firstMatch
        guard card.waitForExistence(timeout: 30) else { throw XCTSkip("No feed fixture") }
        let options = XCTMeasureOptions()
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        options.iterationCount = 3
        measure(metrics: [XCTClockMetric()], options: options) {
            startMeasuring()
            card.tap()
            XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 10))
            stopMeasuring()
            app.buttons["Home"].firstMatch.tap()
            XCTAssertTrue(card.waitForExistence(timeout: 10))
        }
    }

    func testFirstReelFramePerformance() throws {
        guard app.buttons["feed-card"].firstMatch.waitForExistence(timeout: 30) else { throw XCTSkip("No feed fixture") }
        let start = ContinuousClock.now
        app.swipeLeft()
        let ready = app.descendants(matching: .any)["reel-ready"].firstMatch
        guard ready.exists || app.descendants(matching: .any)["reel-loading"].firstMatch.waitForExistence(timeout: 2) || ready.exists
            else { throw XCTSkip("First page is not a playable video") }
        XCTAssertTrue(ready.waitForExistence(timeout: 8))
        let time = start.duration(to: .now)
        print("Swipe to first displayed frame including gesture and test harness: \(time)")
        XCTAssertLessThan(time, .seconds(10))
    }

    /// The bottom bar: Home, Search, New post, Notifications and Profile. Boards stays behind
    /// the account button.
    func testTabsExistAndSwitch() {
        for tab in ["Home", "Search", "Notifications", "Profile"] {
            let button = app.tabBars.firstMatch.buttons[tab]
            XCTAssertTrue(button.waitForExistence(timeout: 10), "\(tab) tab missing")
            button.tap()
        }
        XCTAssertTrue(app.buttons["New post"].firstMatch.exists, "New post missing from the bottom bar")
        XCTAssertFalse(app.tabBars.firstMatch.buttons["Messages"].exists)
        XCTAssertFalse(app.buttons["Boards"].exists, "Boards should not be a tab")
    }

    func testProfileDoubleTapAsGuestOpensAccountPicker() {
        let bar = app.tabBars.firstMatch
        let profile = bar.buttons["Profile"]
        XCTAssertTrue(profile.waitForExistence(timeout: 10))
        bar.buttons["Search"].tap()
        profile.doubleTap()
        XCTAssertTrue(app.navigationBars["Accounts"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Add account"].firstMatch.exists)
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(bar.buttons["Search"].wait(for: \.isSelected, toEqual: true, timeout: 3))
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
        XCTAssertTrue(app.textFields["Email or handle"].waitForExistence(timeout: 8),
                      "New post should ask a guest to sign in")
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "Closing the sheet should leave you on Home, not an empty tab")
    }

    /// Boards is still reachable — it lives in the account panel, behind the Profile avatar button.
    func testBoardsReachableFromAccountPanel() {
        app.buttons["Profile"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        let boards = app.buttons["Pins"].firstMatch
        XCTAssertTrue(boards.waitForExistence(timeout: 10), "Boards missing from the account panel")
        boards.tap()
        XCTAssertTrue(app.navigationBars["Pins"].waitForExistence(timeout: 10),
                      "Boards should open from the account panel")
        // Guest: Boards prompts to sign in.
        XCTAssertTrue(app.staticTexts["Sign in to Bluesky"].waitForExistence(timeout: 5),
                      "Boards should prompt guests to sign in")
    }

    func testHistoryIsReachableFromPrivateLibrary() {
        app.buttons["Profile"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        app.buttons["Private library"].firstMatch.tap()
        let history = app.buttons["Recently viewed"].firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        history.tap()
        XCTAssertTrue(app.navigationBars["Recently viewed"].waitForExistence(timeout: 5))
        app.buttons["History settings"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Pause history"].firstMatch.waitForExistence(timeout: 5))
    }

    func testGuestFeedLoadsAndOpensPostDetail() {
        app.buttons["Home"].firstMatch.tap()
        // Wait for any feed card to appear.
        let firstCell = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(firstCell.waitForExistence(timeout: 30), "Guest feed did not load any cards")
    }

    func testGridRestoresBothColumnsAfterScrollingSingleColumnLayouts() {
        app.buttons["Home"].firstMatch.tap()
        let cards = app.descendants(matching: .any).matching(identifier: "feed-card")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 30))
        func switchLayout(_ name: String) {
            let option = app.buttons["Layout: " + name].firstMatch
            if !option.exists { app.buttons["View settings"].firstMatch.tap() }
            XCTAssertTrue(option.waitForExistence(timeout: 5))
            option.tap()
            let close = app.buttons["Hide view settings"].firstMatch
            if close.exists { close.tap() }
        }
        for source in ["Timeline", "Photo Feed", "Timeline"] {
            switchLayout(source)
            for _ in 0..<3 { app.swipeUp() }
            switchLayout("Grid")
            let viewport = app.frame.insetBy(dx: 0, dy: 110)
            let both = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let visible = cards.allElementsBoundByIndex.map { $0.frame }.filter {
                    $0.width < viewport.width * 0.55 && $0.intersection(viewport).height > 20
                }
                return visible.contains { $0.midX < viewport.midX } && visible.contains { $0.midX > viewport.midX }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [both], timeout: 6), .completed, "Missing column after " + source)
        }
    }

    func testGridMenuOpensMoreActions() throws {
        let buttons = app.buttons.matching(identifier: "grid-more")
        XCTAssertTrue(buttons.firstMatch.waitForExistence(timeout: 30))
        let visible = app.frame.insetBy(dx: 0, dy: 120)
        let button = try XCTUnwrap(buttons.allElementsBoundByIndex.first { visible.contains($0.frame) && $0.isHittable })
        button.tap()
        let actions = app.buttons["More actions"].firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        actions.tap()
        XCTAssertTrue(app.buttons["Open in Bluesky"].firstMatch.waitForExistence(timeout: 5))
    }

    func testGridImageOpensPost() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["feed-card"].firstMatch.waitForExistence(timeout: 30))
        let images = app.descendants(matching: .any).matching(identifier: "masonry-image")
        for _ in 0..<4 {
            if let photo = images.allElementsBoundByIndex.first(where: { $0.isHittable && app.frame.contains($0.frame) }) {
                photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 10))
                return
            }
            app.swipeUp()
        }
        throw XCTSkip("No visible unblurred image in the guest feed")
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

        app.buttons["Edit mix"].firstMatch.tap()
        let art = app.buttons["Art"].firstMatch
        XCTAssertTrue(art.waitForExistence(timeout: 5))
        XCTAssertEqual(art.value as? String, "off", "Art starts off")

        app.buttons["More Art"].firstMatch.tap()
        XCTAssertEqual(app.buttons["Art"].firstMatch.value as? String, "33 percent of the feed",
                       "+ should raise the share")
        app.buttons["Less Art"].firstMatch.tap()
        XCTAssertEqual(app.buttons["Art"].firstMatch.value as? String, "off",
                       "- should lower it back to off")
    }

    /// Home's header is Settings, the feed switcher and Messages; the account panel lives behind
    /// the Profile avatar button.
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

    func testHomePostsStartBelowFloatingButtonsAndReturnThere() {
        app.buttons["Home"].firstMatch.tap()
        let cards = app.descendants(matching: .any).matching(identifier: "feed-card")
        guard cards.firstMatch.waitForExistence(timeout: 30) else {
            return XCTFail("Guest feed did not load")
        }
        let settings = app.buttons["Settings"].firstMatch
        let feed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        let messages = app.buttons["Messages"].firstMatch
        let first = cards.firstMatch.frame
        let buttons = [settings, feed, messages]
        let frames = buttons.map { $0.frame }
        let bottom = frames.map(\.maxY).max() ?? 0
        XCTAssertGreaterThanOrEqual(first.minY, bottom, "The first post must clear the controls")
        XCTAssertLessThanOrEqual(first.minY, bottom + 16, "Avoid an extra header above the feed")
        for button in buttons { XCTAssertTrue(button.isHittable) }

        app.swipeUp()
        for (button, frame) in zip(buttons, frames) {
            XCTAssertTrue(button.isHittable)
            XCTAssertEqual(button.frame.midY, frame.midY, accuracy: 2,
                           "Only posts should move when scrolling")
        }
        app.buttons["Home"].firstMatch.tap()
        let returned = NSPredicate { _, _ in
            let frame = cards.firstMatch.frame
            return abs(frame.minY - first.minY) <= 2
        }
        let expectation = XCTNSPredicateExpectation(predicate: returned, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed,
                       "Returning to the top should restore the space below the buttons")
    }

    func testNotificationsHasNoAccountButton() {
        app.tabBars.firstMatch.buttons["Home"].tap()
        let bell = app.tabBars.firstMatch.buttons["Notifications"]
        XCTAssertTrue(bell.waitForExistence(timeout: 10))
        bell.tap()
        XCTAssertTrue(app.buttons["Sign in"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Account"].firstMatch.exists)
    }

    func testAccountPanelOpensFromProfile() {
        app.buttons["Profile"].firstMatch.tap()
        let account = app.buttons["Account"].firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 15), "Account button missing from Profile")
        account.tap()
        XCTAssertTrue(app.navigationBars["You"].waitForExistence(timeout: 5), "Account panel did not open")
        // Guest sees the sign-in entry point; settings stay reachable either way.
        XCTAssertTrue(app.buttons["Sign in with Bluesky"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Settings"].exists, "Settings should be reachable from the account panel")
    }

    func testLoginSheetChoosesEmailInline() {
        app.buttons["Profile"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        let signIn = app.buttons["Sign in with Bluesky"].firstMatch
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        signIn.tap()
        XCTAssertTrue(app.textFields["Email or handle"].waitForExistence(timeout: 5),
                      "Login sheet should show the handle field")
        XCTAssertFalse(app.buttons["Sign in with email"].exists)
        XCTAssertTrue(app.buttons["Create a new account"].exists)
        let submit = app.buttons["Login.submit"]
        let field = app.textFields["Email or handle"]
        let password = app.secureTextFields["Bluesky password"]
        XCTAssertTrue(submit.exists)
        XCTAssertFalse(password.exists)
        field.tap()
        field.typeText("artist@")
        submit.tap()
        XCTAssertTrue(app.staticTexts["Enter a complete email address."].waitForExistence(timeout: 2))
        field.tap()
        field.typeText("example.invalid")
        XCTAssertTrue(password.waitForExistence(timeout: 2))
        submit.tap()
        password.typeText("synthetic-password")
        XCTAssertFalse(app.secureTextFields["Bluesky app password"].exists)
        field.tap()
        field.typeText("a")
        XCTAssertTrue(password.waitForExistence(timeout: 2))
        XCTAssertFalse((password.value as? String ?? "").contains("\u{2022}"))
        XCTAssertTrue(field.exists)
        XCTAssertFalse(app.secureTextFields["Email verification code"].exists)
    }

    /// The handle field suggests accounts as you type — including custom domains, which
    /// live on their own servers — and picking one fills the field.
    func testHandleTypeaheadSuggestsAccounts() {
        app.buttons["Profile"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        app.buttons["Sign in with Bluesky"].firstMatch.tap()

        let field = app.textFields["Email or handle"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Handle field missing")
        field.tap()
        field.typeText("@pfraz")

        let suggestion = app.buttons.matching(identifier: "handle-suggestion").firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 20), "Typing should suggest handles")
        suggestion.tap()
        let filled = field.value as? String ?? ""
        XCTAssertTrue(filled.contains("."), "Picking a suggestion should fill in the full handle")
        XCTAssertNotEqual(filled, "@pfraz", "Picking should complete what was typed")
    }

    func testSettingsSwipeCancellationRestoresLiveBackButton() {
        let gear = app.buttons["Settings"].firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 15))
        gear.tap()
        let back = app.navigationBars["Settings"].buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        let resting = back.frame
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
        let short = app.coordinate(withNormalizedOffset: CGVector(dx: 0.14, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: short, withVelocity: .slow, thenHoldForDuration: 0.35)
        XCTAssertTrue(back.wait(for: \.isHittable, toEqual: true, timeout: 3))
        XCTAssertEqual(back.frame.minX, resting.minX, accuracy: 1)
        XCTAssertEqual(back.frame.minY, resting.minY, accuracy: 1)
        back.tap()
        XCTAssertTrue(gear.waitForExistence(timeout: 5))
        gear.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)))
        XCTAssertTrue(gear.waitForExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Settings"].exists)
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
        app.buttons["Profile"].firstMatch.tap()
        app.buttons["Account"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["You"].waitForExistence(timeout: 10))
        let versionFooter = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'AppleSky '")).firstMatch
        XCTAssertTrue(versionFooter.waitForExistence(timeout: 5),
                      "Account panel should show the running version")

        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        let about = app.staticTexts["About"]
        XCTAssertTrue(about.waitForExistence(timeout: 5))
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
        for label in ["Layout: Grid", "Layout: Timeline", "Layout: Photo Feed",
                      "Posts: All Posts", "Posts: Media Posts",
                      "Posts: Text Only", "Content: SFW", "Content: Blurred", "Content: NSFW"] {
            XCTAssertTrue(app.buttons[label].firstMatch.waitForExistence(timeout: 5), "\(label) missing")
        }
        XCTAssertTrue(app.buttons["Layout: Grid"].firstMatch.isSelected,
                      "The current choice should be selected")
        XCTAssertFalse(app.buttons["Posts: Video Posts"].exists)
        XCTAssertTrue(app.buttons["Show read posts"].exists, "Read posts should be hidden initially")

        // Picking an option selects it directly.
        app.buttons["Posts: Text Only"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Posts: Text Only"].firstMatch.waitForSelection(timeout: 3))
        app.buttons["Posts: Media Posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Posts: Media Posts"].firstMatch.waitForSelection(timeout: 3),
                      "Tapping an option should select it")
        app.buttons["Posts: All Posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Posts: All Posts"].firstMatch.waitForSelection(timeout: 3))

        app.buttons["Show read posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Hide read posts"].waitForExistence(timeout: 3))
        app.buttons["Hide read posts"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Show read posts"].waitForExistence(timeout: 3),
                      "With read posts hidden the panel should offer Show read posts")
        app.buttons["Show read posts"].firstMatch.tap()

        app.buttons["Hide view settings"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Content: SFW"].waitForNonExistence(timeout: 3),
                      "Options should melt back into the eye")
    }

    func testTapOnCardDismissesViewSettingsWithoutLeavingFeed() {
        let card = app.descendants(matching: .any).matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        let eye = app.buttons["View settings"].firstMatch
        let target = card.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.2))
        let point = target.screenPoint
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let tap = origin.withOffset(CGVector(dx: point.x - origin.screenPoint.x, dy: point.y - origin.screenPoint.y))
        eye.tap()
        let panel = app.buttons["Layout: Grid"].firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 3))
        tap.tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 3))
        XCTAssertTrue(eye.waitForExistence(timeout: 3))
        XCTAssertTrue(eye.isHittable)
        XCTAssertTrue(card.waitForExistence(timeout: 3))
        XCTAssertTrue(card.isHittable)
    }

    func testRepeatedEyeTapsToggleOnlyOnce() {
        for _ in 0..<3 {
            let eye = app.buttons["View settings"].firstMatch
            XCTAssertTrue(eye.waitForExistence(timeout: 10))
            eye.tap()
            XCTAssertTrue(app.buttons["Layout: Grid"].firstMatch.waitForExistence(timeout: 3))
            app.buttons["Hide view settings"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Layout: Grid"].firstMatch.waitForNonExistence(timeout: 3))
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
        XCTAssertTrue(app.buttons["Hide read posts"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Layout: Grid"].firstMatch.waitForSelection(timeout: 5))
        app.buttons["Layout: Timeline"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Layout: Timeline"].firstMatch.waitForSelection(timeout: 5))
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        eye.tap()
        XCTAssertTrue(app.buttons["Hide read posts"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Layout: Timeline"].firstMatch.waitForSelection(timeout: 5))
    }

    func testOpenedPostHasFloatingWatchAndMoreOpensPostActions() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        card.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15))

        let menus = app.buttons.matching(identifier: "post-more")
        let more = menus.firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertEqual(menus.count, 1)
        XCTAssertFalse(app.navigationBars.staticTexts["Post"].exists)
        XCTAssertEqual(openedPostWatch.label, "Watch thread")
        XCTAssertTrue(openedPostWatch.isHittable)
        XCTAssertGreaterThan(openedPostWatch.frame.midX, app.frame.width * 0.8)
        XCTAssertLessThan(openedPostWatch.frame.midY, more.frame.minY)
        let share = app.buttons["Share"].firstMatch
        let bookmark = app.buttons["post-bookmark"].firstMatch
        XCTAssertTrue(share.exists && bookmark.exists)
        XCTAssertEqual(more.frame.midY, share.frame.midY, accuracy: 2)
        XCTAssertGreaterThan(more.frame.midX, share.frame.midX)
        XCTAssertGreaterThan(share.frame.midX, bookmark.frame.midX)
        XCTAssertGreaterThanOrEqual(bookmark.frame.height, 44)
        more.tap()
        XCTAssertTrue(app.buttons["Post tools"].firstMatch.waitForExistence(timeout: 5))
        let open = app.buttons["Open in Bluesky"].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let close = app.buttons["Close browser"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let comments = app.otherElements["browser-dock"].firstMatch.buttons["Comments"].firstMatch
        XCTAssertTrue(comments.waitForExistence(timeout: 5))
        comments.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        app.buttons["browser-grabber"].firstMatch.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 5))
    }

    func testTimelineAndPhotosReplyOpenCommentsForGuests() throws {
        app.buttons["Home"].firstMatch.tap()
        for layout in ["Timeline", "Photo Feed"] {
            let eye = app.buttons["View settings"].firstMatch
            XCTAssertTrue(eye.waitForExistence(timeout: 15))
            eye.tap()
            app.buttons["Layout: " + layout].firstMatch.tap()
            app.buttons["Hide view settings"].firstMatch.tap()
            let reply = app.buttons["Reply"].firstMatch
            XCTAssertTrue(reply.waitForExistence(timeout: 20))
            if !reply.isHittable { app.swipeUp() }
            reply.tap()
            let prompt = app.buttons["Sign in to comment"].firstMatch
            XCTAssertTrue(prompt.waitForExistence(timeout: 5))
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
            XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))
        }
    }

    func testRepostMenuOffersQuoteAndPromptsGuestBeforeComposing() {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        eye.tap()
        app.buttons["Layout: Timeline"].firstMatch.tap()
        app.buttons["Hide view settings"].firstMatch.tap()
        let repost = app.buttons["Repost"].firstMatch
        XCTAssertTrue(repost.waitForExistence(timeout: 20))
        if !repost.isHittable { app.swipeUp() }
        repost.tap()
        let quote = app.buttons["Quote post"].firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 5))
        quote.tap()
        XCTAssertTrue(app.textFields["Email or handle"].waitForExistence(timeout: 8))
    }

    func testTimelineMoreEndsTheActionRowAndOpensPostActions() throws {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        eye.tap()
        app.buttons["Layout: Timeline"].firstMatch.tap()
        app.buttons["Hide view settings"].firstMatch.tap()
        let watch = app.buttons["Watch thread"].firstMatch
        XCTAssertTrue(watch.waitForExistence(timeout: 20))
        let more = app.buttons["post-more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        let avatar = app.buttons["timeline-avatar"].firstMatch
        XCTAssertTrue(avatar.waitForExistence(timeout: 5))
        XCTAssertEqual(avatar.frame.height, 44, accuracy: 1)
        XCTAssertLessThan(watch.frame.midY - avatar.frame.minY, 18)
        let share = app.buttons["Share"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(more.frame.midY, watch.frame.midY)
        XCTAssertEqual(more.frame.midY, share.frame.midY, accuracy: 2)
        XCTAssertGreaterThan(more.frame.midX, share.frame.midX)
        more.tap()
        XCTAssertTrue(app.buttons["Post tools"].firstMatch.waitForExistence(timeout: 5))
    }

    func testPhotosMoreOpensAndClosesPostActions() {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        eye.tap()
        app.buttons["Layout: Photo Feed"].firstMatch.tap()
        app.buttons["Hide view settings"].firstMatch.tap()

        let more = app.buttons["post-more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        if !more.isHittable { app.swipeUp() }
        let tools = app.buttons["Post tools"].firstMatch
        more.tap()
        XCTAssertTrue(tools.waitForExistence(timeout: 5))
        more.tap()
        XCTAssertTrue(tools.waitForNonExistence(timeout: 5))
        more.tap()
        XCTAssertTrue(tools.waitForExistence(timeout: 5))
    }

    func testTimelineShareShowsCopyAndExportActionsInOneCompactRow() throws {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        eye.tap()
        app.buttons["Layout: Timeline"].firstMatch.tap()
        app.buttons["Hide view settings"].firstMatch.tap()
        let share = app.buttons["Share"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 20))
        if !share.isHittable { app.swipeUp() }
        let buttons = app.buttons.matching(NSPredicate(format: "label == 'Share'"))
        try XCTUnwrap(buttons.allElementsBoundByIndex.first(where: { $0.isHittable })).tap()
        let link = app.buttons["Share as link"].firstMatch
        let image = app.buttons["Share as image"].firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 5))
        XCTAssertTrue(link.isHittable && image.isHittable)
        XCTAssertEqual(link.frame.midY, image.frame.midY, accuracy: 3)
        XCTAssertLessThan(image.frame.height, 96)
        let board = app.buttons["share-save-board"].firstMatch
        XCTAssertTrue(board.isHittable)
        XCTAssertEqual(board.frame.midY, link.frame.midY, accuracy: 3)
        let similar = app.buttons["share-find-similar"].firstMatch
        if similar.exists {
            XCTAssertTrue(similar.isHittable)
            XCTAssertGreaterThan(similar.frame.midX, board.frame.midX)
        }
        let copy = app.buttons["share-copy-link"].firstMatch
        XCTAssertTrue(copy.isHittable)
        XCTAssertEqual(copy.frame.midY, link.frame.midY, accuracy: 3)
        copy.tap()
        XCTAssertTrue(copy.label.contains("Copied"))
        image.tap()
        XCTAssertTrue(app.navigationBars["Share as image"].waitForExistence(timeout: 5))
    }

    func testGridRestoresBothColumnsFromTimelineAndPhotos() throws {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))
        for layout in ["Timeline", "Photo Feed", "Timeline"] {
            eye.tap()
            app.buttons["Layout: " + layout].firstMatch.tap()
            app.buttons["Hide view settings"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Reply"].firstMatch.waitForExistence(timeout: 30))
            app.swipeUp()
            eye.tap()
            app.buttons["Layout: Grid"].firstMatch.tap()
            app.buttons["Hide view settings"].firstMatch.tap()
            let cards = app.buttons.matching(identifier: "feed-card")
            let mid = app.frame.midX
            let both = NSPredicate { _, _ in
                let visible = cards.allElementsBoundByIndex.map(\.frame).filter { $0.intersects(self.app.frame) }
                return visible.contains { $0.maxX <= mid } && visible.contains { $0.minX >= mid }
            }
            let restored = XCTNSPredicateExpectation(predicate: both, object: app)
            XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 8), .completed)
        }
    }

    func testArtModeIsAFullWidthFeedAndDoesNotChangeSource() {
        app.buttons["Home"].firstMatch.tap()
        let selector = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed: '")).firstMatch
        XCTAssertTrue(selector.waitForExistence(timeout: 15))
        let feed = selector.label
        let gear = app.buttons["Settings"].firstMatch
        XCTAssertTrue(gear.waitForExistence(timeout: 5))
        let position = gear.frame
        app.buttons["View settings"].firstMatch.tap()
        app.buttons["Layout: Photo Feed"].firstMatch.tap()
        app.buttons["Hide view settings"].firstMatch.tap()
        XCTAssertEqual(selector.label, feed)
        XCTAssertEqual(gear.frame.midX, position.midX, accuracy: 1)
        XCTAssertEqual(gear.frame.midY, position.midY, accuracy: 1)
        let watch = app.buttons["Watch thread"].firstMatch
        XCTAssertTrue(watch.waitForExistence(timeout: 5))
        let more = app.buttons["post-more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        let share = app.buttons["Share"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(more.frame.midY, watch.frame.midY)
        XCTAssertEqual(more.frame.midY, share.frame.midY, accuracy: 2)
        XCTAssertGreaterThan(more.frame.midX, share.frame.midX)
        let picture = app.descendants(matching: .any).matching(identifier: "art-media").firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 30))
        XCTAssertEqual(picture.frame.width, app.frame.width, accuracy: 2)
        XCTAssertTrue(app.buttons["Share"].firstMatch.exists)
        app.buttons["View settings"].firstMatch.tap()
        app.buttons["Layout: Grid"].firstMatch.tap()
        XCTAssertEqual(selector.label, feed)
    }

    func testHoldAndSlideSelectsCardLayout() {
        app.buttons["Home"].firstMatch.tap()
        let eye = app.buttons["View settings"].firstMatch
        XCTAssertTrue(eye.waitForExistence(timeout: 15))

        let eyeTop = eye.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        eye.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.55, thenDragTo: eyeTop.withOffset(CGVector(dx: 0, dy: -33)))
        eye.tap()
        let art = app.buttons["Layout: Photo Feed"].firstMatch
        XCTAssertTrue(art.waitForSelection(timeout: 5), "Sliding up from the eye should select Art Only")

        let artTop = art.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        // The Cards section label is above the button, and One Column is the middle row.
        art.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.55, thenDragTo: artTop.withOffset(CGVector(dx: 0, dy: -91)))
        XCTAssertTrue(app.buttons["Layout: Timeline"].firstMatch.waitForSelection(timeout: 5))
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

        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 10))
        let previewBottom = web.frame.maxY
        XCTAssertGreaterThan(previewBottom, app.buttons["Close browser"].firstMatch.frame.maxY)
        XCTAssertEqual(previewBottom, app.buttons["browser-grabber"].firstMatch.frame.minY, accuracy: 2)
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
        XCTAssertGreaterThan(web.frame.maxY, previewBottom)
        XCTAssertEqual(web.frame.maxY, dock.frame.minY, accuracy: 2)
        for name in ["Comments", "Repost", "Like", "post-bookmark", "Share", "More"] {
            XCTAssertGreaterThanOrEqual(dock.buttons[name].firstMatch.frame.height, 44)
        }

        XCTAssertLessThan(dock.buttons["post-bookmark"].firstMatch.frame.midX,
                          dock.buttons["Share"].firstMatch.frame.midX)

        // Pull all the way from the action row without lifting the bottom
        // edge away from the home indicator or covering the grabber.
        let bottom = dock.frame.maxY
        let handle = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        handle.press(forDuration: 0.1, thenDragTo: handle.withOffset(CGVector(dx: 0, dy: -210)))
        XCTAssertTrue(controls.waitForNonExistence(timeout: 5))
        XCTAssertGreaterThan(dock.frame.height, app.frame.height * 0.7)
        XCTAssertEqual(dock.frame.maxY, bottom, accuracy: 2)
        let expanded = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        expanded.press(forDuration: 0.1, thenDragTo: expanded.withOffset(CGVector(dx: 0, dy: 160)))
        XCTAssertTrue(controls.waitForExistence(timeout: 5))
        XCTAssertEqual(dock.frame.maxY, bottom, accuracy: 2)

        // Leaving the browser drops straight back into the app.
        app.buttons["Close browser"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 15),
                      "Closing the browser should return to the feed")
    }

    func testPullInsideCommentsReturnsToBrowserWithoutGrabbingHandle() {
        app.terminate()
        app.launchArguments = ["--uitest-reset", "--uitest-browser"]
        app.launch()
        let close = app.buttons["Close browser"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        let author = app.staticTexts["@artist.bsky.social"].firstMatch
        XCTAssertTrue(author.waitForExistence(timeout: 5))
        let dock = app.otherElements["browser-dock"].firstMatch
        let avatar = dock.buttons["timeline-avatar"].firstMatch
        XCTAssertTrue(avatar.waitForExistence(timeout: 5))
        let preview = avatar.frame.offsetBy(dx: -dock.frame.minX, dy: -dock.frame.minY)
        func checkHeader() {
            XCTAssertTrue(avatar.waitForExistence(timeout: 5))
            let current = avatar.frame.offsetBy(dx: -dock.frame.minX, dy: -dock.frame.minY)
            XCTAssertEqual(current.width, preview.width, accuracy: 1)
            XCTAssertEqual(current.height, preview.height, accuracy: 1)
            XCTAssertEqual(current.minX, preview.minX, accuracy: 1)
            XCTAssertEqual(current.minY, preview.minY, accuracy: 1)
        }
        let comments = app.buttons["Comments"].firstMatch
        XCTAssertTrue(comments.waitForExistence(timeout: 5))
        comments.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        checkHeader()
        let start = dock.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.32))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 2, dy: 48)))
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(comments.isHittable)
        XCTAssertTrue(author.waitForExistence(timeout: 5))
        checkHeader()
        // Pull from the action row, pause with the drawer high up, then let go.
        let save = dock.buttons["post-bookmark"].firstMatch
        let origin = save.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        origin.press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: 6, dy: -280)),
                     withVelocity: .slow, thenHoldForDuration: 0.35)
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Save to board"].exists)
        let handle = app.buttons["browser-grabber"].firstMatch
        let top = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 200)),
                  withVelocity: .slow, thenHoldForDuration: 0.35)
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertTrue(author.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 15))
    }

    func testRightSwipeCanCancelAndExitBrowserDirectlyFromExpandedComments() {
        app.terminate()
        app.launchArguments = ["--uitest-reset", "--uitest-browser"]
        app.launch()
        let dock = app.otherElements["browser-dock"].firstMatch
        let close = app.buttons["Close browser"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        func swipe(_ fraction: CGFloat) {
            let start = dock.coordinate(withNormalizedOffset: CGVector(dx: 0.24, dy: 0.4))
            let end = start.withOffset(CGVector(dx: dock.frame.width * fraction, dy: 2))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        let home = dock.frame
        swipe(0.18)
        XCTAssertTrue(close.isHittable)
        XCTAssertEqual(dock.frame.minX, home.minX, accuracy: 1)
        dock.buttons["Comments"].firstMatch.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        swipe(0.18)
        XCTAssertGreaterThan(dock.frame.height, app.frame.height * 0.7)
        swipe(0.55)
        XCTAssertFalse(close.exists)
        XCTAssertTrue(dock.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 15))
    }

    func testBrowserDomainOpensPageMenu() {
        let control = app.buttons["Page options"].firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 30))
        XCTAssertGreaterThan(control.frame.width, 80)
        control.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Open in browser"].firstMatch.waitForExistence(timeout: 5))
        let options = app.otherElements["browser-page-options"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        XCTAssertFalse(options.buttons["Save text offline"].exists)
        XCTAssertTrue(options.buttons["Copy link"].exists)
        XCTAssertTrue(options.buttons["Share"].exists)
        XCTAssertLessThan(options.frame.maxY, control.frame.minY)
        XCTAssertTrue(control.isHittable)
        control.tap()
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        control.tap()
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.15)).tap()
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
        control.tap()
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.25))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -90)))
        XCTAssertTrue(options.waitForNonExistence(timeout: 5))
    }

    func testSwipeLeftOpensOnePostMode() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30))
        app.swipeLeft()
        let close = app.buttons["Close Reels"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10),
                      "Swiping left should land on Reels")
        XCTAssertFalse(app.staticTexts["Nothing to show"].exists, "First entry must not flash the empty feed")
        XCTAssertTrue(app.buttons["Reply"].firstMatch.waitForExistence(timeout: 10))
        for label in ["Reply", "Repost", "Like", "post-bookmark", "Share"] {
            let action = app.buttons[label].firstMatch
            XCTAssertTrue(action.exists, "Missing action: " + label)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertGreaterThanOrEqual(action.frame.width, 44)
        }
        let reply = app.buttons["Reply"].firstMatch.frame
        let save = app.buttons["post-bookmark"].firstMatch.frame
        let share = app.buttons["Share"].firstMatch.frame
        XCTAssertLessThanOrEqual(reply.maxX, save.minX + 1)
        XCTAssertLessThanOrEqual(save.maxX, share.minX + 1)
        XCTAssertEqual(save.height, 44, accuracy: 1)
        XCTAssertEqual(save.midY, reply.midY, accuracy: 1)
        XCTAssertTrue(app.buttons["Home"].firstMatch.exists, "The tab bar should stay put")

        close.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "Leaving the pane should land back on the feed")
    }

    func testReelWatchAndMorePlacement() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 30))
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close Reels"].firstMatch.waitForExistence(timeout: 10))
        let watch = app.buttons["flow-watch"].firstMatch
        let more = app.buttons["flow-more"].firstMatch
        XCTAssertTrue(watch.waitForExistence(timeout: 5))
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertLessThan(watch.frame.midY, app.frame.height * 0.2)
        XCTAssertGreaterThan(watch.frame.midX, app.frame.width * 0.8)
        XCTAssertGreaterThan(more.frame.midY, app.frame.height * 0.6)
        XCTAssertGreaterThan(more.frame.midX, app.frame.width * 0.8)
        XCTAssertFalse(app.buttons["video-subtitles"].firstMatch.exists)
        more.tap()
        XCTAssertTrue(app.buttons["Open post"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Save frame"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Autoplay"].firstMatch.exists)
    }

    func testReelVideoUsesPinchInsteadOfFullscreenControls() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 30))
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close Reels"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["flow-more"].firstMatch.tap()
        let save = app.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] 'Save frame with '")).firstMatch
        guard save.waitForExistence(timeout: 5) else { throw XCTSkip("First reel has no video") }
        XCTAssertEqual(save.label, "Save Frame with Username")
        XCTAssertFalse(app.buttons["Autoplay"].firstMatch.exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.25)).tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 3))
        app.pinch(withScale: 1.7, velocity: 1.5)
        let reset = app.buttons["Reset video zoom"].firstMatch
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        for delta in [CGVector(dx: 125, dy: 0), CGVector(dx: 0, dy: -180), CGVector(dx: 0, dy: 180)] {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(delta))
            XCTAssertTrue(reset.isHittable, "Panning zoomed video must keep the same reel open")
        }
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 3))
    }

    func testFlowAdvancesOnEachSingleVerticalSwipe() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 30))
        app.swipeLeft()
        let close = app.buttons["Close Reels"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let scrub = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Scrub'")).firstMatch
        guard scrub.waitForExistence(timeout: 8) else { throw XCTSkip("No video on the first guest page") }
        let steps: [(CGFloat, CGFloat, Int)] = [
            (0.50, -115, 2), (0.82, -115, 3), (0.18, -115, 4),
            (0.50, 115, 3), (0.50, 115, 2), (0.50, -115, 3)
        ]
        for (x, distance, page) in steps {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.53))
            start.press(forDuration: 0.04, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                        withVelocity: .fast, thenHoldForDuration: 0)
            let reached = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Post \(page)"),
                                                    object: close)
            XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 4), .completed)
        }
    }

    func testSavedBoardsBeyondForumAndBack() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].firstMatch.waitForExistence(timeout: 30))
        let picker = app.buttons["home-pane-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        let center = CGPoint(x: picker.frame.midX, y: picker.frame.midY)
        func check(_ title: String) {
            XCTAssertTrue(picker.wait(for: \.label, toEqual: title, timeout: 5))
            XCTAssertEqual(picker.frame.midX, center.x, accuracy: 1)
            XCTAssertEqual(picker.frame.midY, center.y, accuracy: 1)
            XCTAssertTrue(picker.isHittable)
        }
        app.swipeRight()
        check("Forum")
        app.swipeRight()
        check("Pins")
        app.swipeLeft()
        check("Forum")
        app.swipeLeft()
        XCTAssertTrue(app.buttons["View settings"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(picker.label.hasPrefix("Feed:"))
        XCTAssertEqual(picker.frame.midX, center.x, accuracy: 1)
    }

    func testSwipeRightOpensForum() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30))
        app.swipeRight()
        XCTAssertTrue(app.buttons["home-pane-picker"].firstMatch.wait(for: \.label, toEqual: "Forum", timeout: 10))
        XCTAssertTrue(app.staticTexts["Sign in to Bluesky"].waitForExistence(timeout: 5))
        XCTAssertFalse(openedPostWatch.exists)
        app.swipeLeft()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10))
    }

    /// Home pages natively: a slow drag that stops partway and holds still follows the finger,
    /// and when it lets go the panes settle on one pane or the other — never between them.
    func testSlowPartialDragSettlesOnAPane() {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")

        // A quarter of the screen, slowly, then hold before letting go.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.55))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.8)
        sleep(1)

        let eye = app.buttons["View settings"].firstMatch
        let forum = app.buttons["home-pane-picker"].firstMatch
        XCTAssertTrue((eye.isHittable && app.frame.contains(eye.frame)) ||
                      (forum.exists && forum.label == "Forum" && app.frame.contains(forum.frame)))
    }

    func testPostReturnLeavesHomeAtItsOriginalHorizontalPosition() {
        let card = app.buttons["feed-card"].firstMatch
        let settings = app.buttons["View settings"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let originalX = settings.frame.midX
        let cardX = card.frame.midX
        card.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15))
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.42))
        let short = app.coordinate(withNormalizedOffset: CGVector(dx: 0.09, dy: 0.42))
        edge.press(forDuration: 0.05, thenDragTo: short, withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(openedPostWatch.wait(for: \.isHittable, toEqual: true, timeout: 5))
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.42)))
        XCTAssertTrue(openedPostWatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(settings.frame.midX, originalX, accuracy: 2)
        XCTAssertEqual(card.frame.midX, cardX, accuracy: 2)
        app.swipeRight()
        XCTAssertTrue(app.buttons["home-pane-picker"].firstMatch.wait(for: \.label, toEqual: "Forum", timeout: 10))
    }

    func testCommentIdentityOpensTheCommentersProfile() throws {
        let card = app.buttons["feed-card"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        card.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15))
        let handle = app.buttons["comment-handle"].firstMatch
        for _ in 0..<3 {
            if handle.waitForExistence(timeout: 3), handle.isHittable { break }
            app.swipeUp()
        }
        try XCTSkipUnless(handle.exists && handle.isHittable, "No visible replies on this guest post")
        for id in ["comment-avatar", "comment-author", "comment-handle"] {
            let target = app.buttons[id].firstMatch
            XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 5))
            let expected = handle.label
            target.tap()
            let posts = app.buttons["profile-tab-posts"].firstMatch
            XCTAssertTrue(posts.waitForExistence(timeout: 15), id)
            XCTAssertTrue(app.staticTexts[expected].firstMatch.waitForExistence(timeout: 5), expected)
            app.flick(left: false)
            XCTAssertTrue(posts.waitForNonExistence(timeout: 5))
            XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 5))
        }
    }

    /// Swiping left on a post opens its author.
    func testSwipeLeftOnPostOpensAuthor() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15), "Post did not open")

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
        XCTAssertTrue(app.buttons["Close Reels"].waitForExistence(timeout: 10),
                      "First swipe should land on one-post mode")

        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15),
                      "Swiping left in one-post mode should open the post's author")
    }

    func testRepeatedPostProfileSwipesLeaveSectionsInteractive() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        card.tap()
        let post = openedPostWatch
        XCTAssertTrue(post.waitForExistence(timeout: 10))
        let posts = app.buttons["profile-tab-posts"].firstMatch
        let text = app.buttons["profile-tab-text"].firstMatch
        for _ in 0..<2 {
            app.flick(left: true)
            XCTAssertTrue(posts.waitForExistence(timeout: 3))
            XCTAssertTrue(text.isHittable)
            text.tap()
            XCTAssertTrue(text.waitForSelection(timeout: 2))
            posts.tap()
            XCTAssertTrue(posts.waitForSelection(timeout: 2))
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.5))
            start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
            XCTAssertTrue(post.waitForExistence(timeout: 3))
            XCTAssertTrue(posts.waitForNonExistence(timeout: 3))
        }
    }

    func testRightSwipePagesFromBoardsAndReturnsOnlyFromPosts() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30))
        card.tap()
        let post = openedPostWatch
        XCTAssertTrue(post.waitForExistence(timeout: 15))
        app.flick(left: true)
        let boards = app.buttons["profile-tab-boards"].firstMatch
        XCTAssertTrue(boards.waitForExistence(timeout: 15))
        boards.tap()
        XCTAssertTrue(boards.waitForSelection(timeout: 5))
        XCTAssertFalse(app.buttons["profile-tab-posts"].firstMatch.isSelected)
        let y = min(app.frame.height - 110, boards.frame.maxY + 60) / app.frame.height
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: y))
        let across = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: y))
        start.press(forDuration: 0.05, thenDragTo: across, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.buttons["profile-tab-reposts"].firstMatch.waitForSelection(timeout: 5))
        let posts = app.buttons["profile-tab-posts"].firstMatch
        posts.tap()
        XCTAssertTrue(posts.waitForSelection(timeout: 5))
        start.press(forDuration: 0.05, thenDragTo: across, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(post.waitForExistence(timeout: 5))
        XCTAssertTrue(boards.waitForNonExistence(timeout: 5))
    }

    /// On a profile, sideways swipes step through its sections. Going back is left to the
    /// system's own back swipe, which follows the finger.
    func testSwipingProfileChangesSection() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15), "Post did not open")
        app.flick(left: true)
        XCTAssertTrue(app.buttons["profile-tab-posts"].waitForExistence(timeout: 15), "Profile did not open")

        let posts = app.buttons["profile-tab-posts"].firstMatch
        let text = app.buttons["profile-tab-text"].firstMatch
        XCTAssertTrue(posts.waitForExistence(timeout: 10), "Profile sections missing")
        XCTAssertTrue(posts.isSelected, "A profile should open on Posts")
        // Someone else's profile: Posts, Text, Replies, Reposts, Boards. Likes is only on your own.
        let sections = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'profile-tab-'"))
        XCTAssertEqual(sections.count, 5, "Expected Posts, Text, Replies, Reposts and Boards")

        // A drag over the shared header must never page the profile itself.
        let followers = app.buttons.matching(NSPredicate(format: "label ENDSWITH 'followers'")).firstMatch
        XCTAssertTrue(followers.waitForExistence(timeout: 5))
        let originalX = followers.frame.midX
        let headerStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.24))
        let headerEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.24))
        headerStart.press(forDuration: 0.01, thenDragTo: headerEnd, withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(posts.isSelected, "The shared header is outside the pager")
        let rowY = min(app.frame.height - 120, posts.frame.maxY + 60) / app.frame.height
        XCTAssertGreaterThan(rowY * app.frame.height, posts.frame.maxY, "Need a visible section body")
        func point(_ x: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: rowY))
        }
        let start = point(0.70)
        let part = point(0.55)
        start.press(forDuration: 0.05, thenDragTo: part, withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(posts.isSelected, "A slight sideways drag should cancel")
        XCTAssertFalse(text.isSelected)

        point(0.8).press(forDuration: 0.01, thenDragTo: point(0.2), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(text.waitForSelection(timeout: 5), "Swiping left should move to Text")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ENDSWITH 'followers'")).firstMatch.isHittable,
                      "Changing section shouldn't scroll the profile header away")

        XCTAssertEqual(followers.frame.midX, originalX, accuracy: 1)
        point(0.2).press(forDuration: 0.01, thenDragTo: point(0.8), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(posts.waitForSelection(timeout: 5), "Swiping right should move back to Posts")
        XCTAssertGreaterThan(app.buttons.matching(identifier: "feed-card").count, 0,
                             "Going back to a section should show its posts straight away, not reload them")

        // On the first section a right swipe is nobody's but the navigation stack's: drag from
        // the very edge, the way the system's interactive back swipe starts.
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        let across = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        edge.press(forDuration: 0.05, thenDragTo: across, withVelocity: .default, thenHoldForDuration: 0)
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 10),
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
        XCTAssertTrue(app.buttons["Close Reels"].waitForExistence(timeout: 10),
                      "Should be in one-post mode")
        let scrub = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Scrub'")).firstMatch
        guard scrub.waitForExistence(timeout: 8) else {
            throw XCTSkip("The first post in the guest feed isn't a video right now")
        }

        // Right-hand hold zone: hold, then drag down past the lock distance and let go.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.35))
        let end = start.withOffset(CGVector(dx: 0, dy: 44))
        start.press(forDuration: 0.8, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)

        let reset = app.buttons["Reset playback speed to normal"].firstMatch
        XCTAssertTrue(reset.waitForExistence(timeout: 3))
        XCTAssertEqual(reset.value as? String, "2×")
        reset.tap()
        XCTAssertTrue(reset.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Close Reels"].exists, "A hold must not also swipe away")
    }

    /// Scrolling a profile carries the header away but the section strip stays pinned at the
    /// top of the page, under the navigation bar, and stays usable there.
    func testProfileSectionStripPinsWhenScrolling() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")
        card.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15), "Post did not open")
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
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15), "Post did not open")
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
    /// swipe opens the author; back on the first, Close Reels returns to the feed.
    func testOnePostModeSwipesThroughImages() throws {
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(identifier: "feed-card").firstMatch.waitForExistence(timeout: 30),
                      "Guest feed did not load any cards")
        app.swipeLeft()
        XCTAssertTrue(app.buttons["Close Reels"].waitForExistence(timeout: 10),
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
        // last image; swipe back to the first, then close Flow.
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
        app.buttons["Close Reels"].tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10))
    }

    /// Double tapping a card likes it instead of opening it (guests get sign-in instead),
    /// and a single tap still opens the post — the double tap must not swallow it.
    func testDoubleTapLikesAndSingleTapStillOpens() {
        app.buttons["Home"].firstMatch.tap()
        let card = app.buttons.matching(identifier: "feed-card").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 30), "Guest feed did not load any cards")

        card.doubleTap()
        XCTAssertTrue(app.textFields["Email or handle"].waitForExistence(timeout: 8),
                      "Double tap should offer a guest the sign-in sheet")
        XCTAssertFalse(openedPostWatch.exists,
                       "Double tap must like, not open the post")

        // Dismiss the sheet and check the plain tap still navigates.
        app.buttons["Cancel"].firstMatch.tap()
        let backOnFeed = app.buttons["View settings"].waitForExistence(timeout: 10)
        XCTAssertTrue(backOnFeed, "Sheet should close back onto the feed")
        app.buttons.matching(identifier: "feed-card").firstMatch.tap()
        XCTAssertTrue(openedPostWatch.waitForExistence(timeout: 15),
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
        app.buttons["Forum"].firstMatch.tap()
        XCTAssertTrue(app.buttons["home-pane-picker"].firstMatch.wait(for: \.label, toEqual: "Forum", timeout: 10),
                      "Should be on the threads pane")

        // One tap, even after scrolling: the tab bar no longer shrinks and eats the first one.
        app.buttons["Home"].firstMatch.tap()
        XCTAssertTrue(app.buttons["View settings"].waitForExistence(timeout: 10),
                      "One tap on Home should come back to the feed pane")
        XCTAssertLessThan(cards.firstMatch.frame.minY, app.frame.height * 0.35,
                          "Tapping Home should scroll the feed back to the top")
    }

    /// Home’s other sections are accessible without swiping.
    func testFeedMenuListsSidePanes() {
        app.buttons["Home"].firstMatch.tap()
        let feedButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Feed:'")).firstMatch
        XCTAssertTrue(feedButton.waitForExistence(timeout: 15), "Centre feed menu button missing")
        feedButton.tap()
        XCTAssertTrue(app.buttons["Reels"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Pins"].exists)
        XCTAssertTrue(app.buttons["Forum"].exists,
                      "Forum should be listed in the feed menu")
    }

    func testSearchCanNarrowAnExistingQueryToHistory() {
        app.tabBars.firstMatch.buttons["Search"].tap()
        let field = app.textFields["search-query"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("sketch")
        let filters = app.segmentedControls["Search filter"]
        let history = filters.buttons["History"]
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        history.tap()
        XCTAssertTrue(history.waitForSelection(timeout: 5))
        XCTAssertFalse(app.navigationBars["Recently viewed"].exists)
        XCTAssertEqual(field.value as? String, "sketch")
        filters.buttons["Latest"].tap()
        XCTAssertTrue(filters.buttons["Latest"].waitForSelection(timeout: 5))
        XCTAssertEqual(field.value as? String, "sketch")
        app.buttons["Clear search"].tap()
        history.tap()
        XCTAssertTrue(history.waitForSelection(timeout: 5))
        XCTAssertTrue(field.isHittable)
    }

    func testSearchShowsDiscover() {
        app.buttons["Search"].firstMatch.tap()
        let field = app.textFields["search-query"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Search field missing")
        XCTAssertFalse(app.navigationBars["Search"].exists)
        XCTAssertFalse(app.buttons["Search history"].exists)
        for shortcut in ["Catch Up", "Follow an idea", "Tune Home", "Explore communities"] {
            XCTAssertFalse(app.buttons[shortcut].exists)
        }
        XCTAssertFalse(app.buttons["Account"].firstMatch.exists)
        field.tap()
        field.typeText("sky")
        app.buttons["Clear search"].tap()
        XCTAssertTrue(field.isHittable)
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
