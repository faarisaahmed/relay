import XCTest

/// Everything that looks tappable answers, wherever it is touched.
final class Buttons: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    func testMenuTwice() {
        let app = Demo.start()
        for t in [2, 0, 1, 4, 3, 2] {
            for _ in 0..<3 { app.menu(t).tap(); usleep(250_000) }
            XCTAssertEqual(app.state, .runningForeground, "tab \(t) pressed again")
            XCTAssert(app.menu(t).isSelected)
        }
        app.swipeUp(); usleep(500_000)
        app.menu(2).tap(); usleep(900_000)
        app.snap("settings-again")
        let me = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Sam Rivers'")).firstMatch
        XCTAssert(me.exists && me.frame.midY > 100 && me.frame.midY < 400, "pressing Settings again goes back to its top")
        app.open("Privacy"); XCTAssert(app.navigationBars["Privacy"].waitForExistence(timeout: 4)); app.snap("privacy")
        app.back(); usleep(700_000); app.menu(2).tap(); usleep(400_000)
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Lines of a list, touched in the empty space at their right.
    func testLines() {
        let app = Demo.start()
        func far(_ e: XCUIElement) { e.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap(); usleep(900_000) }
        far(app.cells.containing(.staticText, identifier: "Archived").firstMatch)
        XCTAssert(app.navigationBars["Archived"].exists, "the archive line"); app.back(); usleep(700_000)
        app.navigationBars.buttons["New chat"].firstMatch.tap(); usleep(900_000); app.snap("new-chat")
        far(app.cells.containing(.staticText, identifier: "Dad").firstMatch)
        XCTAssert(app.textViews.firstMatch.waitForExistence(timeout: 4) || app.textFields["Message"].exists, "a contact opens their chat"); app.snap("contact-chat")
        app.back(); usleep(700_000)
        app.chat("Maya Okafor").tap(); usleep(900_000)
        app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS 'Maya Okafor'")).firstMatch.tap(); usleep(900_000); app.snap("info")
        let g = app.cells.containing(.staticText, identifier: "Saturday hike 🥾").firstMatch
        for _ in 0..<5 where !(g.exists && g.isHittable) { app.swipeUp(); usleep(400_000) }
        if g.exists { far(g); app.snap("common"); XCTAssert(app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS 'Saturday hike'")).firstMatch.exists, "a group in common opens") } else { XCTFail("no groups in common shown") }
    }

    func testCommunities() {
        let app = Demo.start()
        app.menu(3).tap(); usleep(500_000)
        app.cells.containing(.staticText, identifier: "Harbour Neighbours").firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)).tap(); usleep(900_000); app.snap("community")
        XCTAssert(app.buttons["Chats"].exists || app.navigationBars.buttons["Communities"].exists, "the community opens")
        app.back(); usleep(600_000)
        app.menu(1).tap(); usleep(400_000)
        app.cells.containing(.staticText, identifier: "Priya Raman").firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap(); usleep(1_000_000); app.snap("status")
    }
}
