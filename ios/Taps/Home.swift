import XCTest

/// Widgets on the Home Screen: adding them, choosing people, and tapping.
final class Home: XCTestCase {
    let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    override func setUp() { continueAfterFailure = false }

    private func add(_ page: Int, tour: Int = 0) {
        XCUIDevice.shared.press(.home); sleep(1); XCUIDevice.shared.press(.home); sleep(1)
        home.swipeLeft(); usleep(800_000)
        home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72)).press(forDuration: 1.6); sleep(1)
        let plus = home.buttons["Add Widget"].firstMatch
        XCTAssert(plus.waitForExistence(timeout: 5), home.debugDescription); plus.tap(); sleep(1)
        if home.buttons["Add Widget"].firstMatch.exists && !home.searchFields.firstMatch.exists { home.buttons["Add Widget"].firstMatch.tap(); sleep(1) }
        let f = home.searchFields.firstMatch
        XCTAssert(f.waitForExistence(timeout: 6)); f.tap(); f.typeText("Relay"); sleep(2); home.snap("gallery-search")
        home.collectionViews.cells.matching(NSPredicate(format: "label CONTAINS 'Relay'")).firstMatch.tap(); sleep(2)
        for _ in 0..<page { home.swipeLeft(); usleep(700_000) }
        home.snap("gallery-\(page)")
        if tour > 0 { for i in 1..<tour { home.swipeLeft(); usleep(900_000); home.snap("gallery-\(i)") }; return }
        let add = home.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'")).allElementsBoundByIndex.filter { $0.frame.midY > home.frame.height * 0.7 }.last
        XCTAssertNotNil(add); add?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); sleep(2)
        let done = home.buttons["Done"].firstMatch; if done.exists { done.tap() }; sleep(2)
    }

    func testPeople() {
        let app = Demo.start(); sleep(4)
        add(0)
        home.snap("home-people")
        let maya = home.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Maya Okafor'")).firstMatch
        XCTAssert(maya.waitForExistence(timeout: 5), home.debugDescription)
        maya.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssert(app.wait(for: .runningForeground, timeout: 8)); sleep(2); app.snap("home-tapped")
        XCTAssert(app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS 'Maya Okafor'")).firstMatch.exists, "the tap opens that chat")
    }

    func testGallery() { _ = Demo.start(); sleep(4); add(0, tour: 10) }

    /// Picks who is in a widget that is already there.
    func testChoose() {
        let app = Demo.start(); sleep(4)
        add(0)
        let w = home.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Maya Okafor'")).firstMatch
        XCTAssert(w.waitForExistence(timeout: 5)); w.press(forDuration: 1.3); sleep(1)
        home.buttons["Edit Widget"].firstMatch.tap(); sleep(2); home.snap("choose-1")
        let rows = home.buttons.matching(NSPredicate(format: "label CONTAINS 'Choose' OR label CONTAINS 'Add Chat' OR label CONTAINS 'Add '"))
        XCTAssert(rows.firstMatch.waitForExistence(timeout: 4), home.debugDescription)
        rows.firstMatch.tap(); sleep(2); home.snap("choose-2")
        let dad = home.descendants(matching: .any).matching(NSPredicate(format: "label == 'Dad'")).firstMatch
        XCTAssert(dad.waitForExistence(timeout: 5), home.debugDescription); dad.tap(); sleep(2); home.snap("choose-3")
        XCUIDevice.shared.press(.home); sleep(3); home.snap("choose-4")
        let d = home.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Dad'")).firstMatch
        XCTAssert(d.waitForExistence(timeout: 5)); d.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssert(app.wait(for: .runningForeground, timeout: 8)); sleep(2); app.snap("choose-5")
        XCTAssert(app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS 'Dad'")).firstMatch.exists, "the person picked opens")
    }
}
