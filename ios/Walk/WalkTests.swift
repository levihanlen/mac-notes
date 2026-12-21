import XCTest

/// The walk in the README, in the simulator: play, lock, keep, stop, listen back. The
/// simulator hears what the app plays instead of a microphone, and is silent, so this never
/// listens to the room it runs in. Its screenshots are the point as much as its checks.
final class WalkTests: XCTestCase {
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() { continueAfterFailure = true }

    func testPlayLockKeepStop() {
        app.launchEnvironment["CLICKS"] = "1"
        app.launch()
        shot("1 opened")
        let play = app.buttons["play"]
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        let ready = expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: play)
        wait(for: [ready], timeout: 10)

        // A loop, so it's still going after a slow lock.
        app.buttons["loop from here"].tap()
        play.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'listening,'")).firstMatch.waitForExistence(timeout: 5))
        sleep(2)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'loop from'")).firstMatch.tap()
        sleep(1)
        shot("2 playing")

        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
        shot("3 locked")
        // Asked once, the first time there's a card.
        let allow = springboard.buttons["Allow"]
        if allow.exists { allow.tap() }
        sleep(1)
        let keep = springboard.buttons["keep"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5), "no card on the lock screen")
        keep.tap()
        sleep(3)
        shot("4 keep pressed while locked")
        let stop = springboard.buttons["stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5), "keep did nothing while locked")
        stop.tap()
        sleep(2)
        shot("5 stopped while locked")

        app.activate()
        XCTAssertTrue(app.staticTexts["take 1"].waitForExistence(timeout: 5) || app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'take 1'")).firstMatch.exists)
        shot("6 the takes")
        app.swipeUp()
        shot("7 the readout")

        app.buttons["check timing (plays clicks)"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'takes land'")).firstMatch.waitForExistence(timeout: 12))
        shot("8 timing")
    }

    private func shot(_ name: String) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = .keepAlways
        add(picture)
    }
}
