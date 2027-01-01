import XCTest

/// Colours and backgrounds, chosen by tapping them.
final class Looks: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    func testColours() {
        let app = Demo.start()
        app.menu(2).tap(); app.open("Look and themes"); app.open("Colors")
        let purple = app.buttons["Purple"]
        XCTAssert(purple.waitForExistence(timeout: 5)); app.snap("colors-before")
        purple.middle.tap(); usleep(500_000)
        XCTAssert(purple.isSelected, "a preset answers in its middle"); app.snap("colors-purple")
        app.swipeUp(); usleep(700_000)
        let v = app.sliders["Vibrancy"]
        XCTAssert(v.exists)
        let was = v.value as? String
        v.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5)).press(forDuration: 0.05, thenDragTo: v.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
        usleep(400_000)
        XCTAssertNotEqual(was, v.value as? String, "the vibrancy slider moves"); app.snap("colors-vivid")
        app.open("Your bubbles"); usleep(600_000); app.snap("one-color")
        let b = app.buttons.matching(identifier: "Blue").element(boundBy: 1)
        b.middle.tap(); usleep(400_000)
        XCTAssert(b.isSelected, "a swatch answers"); app.snap("one-color-blue")
        app.back(); usleep(600_000); app.back(); usleep(600_000); app.back(); usleep(600_000)
        app.menu(0).tap(); usleep(500_000); app.snap("list-purple")
        app.chat("Maya Okafor").tap(); usleep(1_200_000); app.snap("chat-purple")
    }

    func testBackgrounds() {
        let app = Demo.start()
        app.menu(2).tap(); app.open("Look and themes"); app.open("Wallpaper")
        for n in ["Glow", "Dots", "Waves", "Doodles", "Paper", "Grid"] {
            let t = app.buttons[n]
            XCTAssert(t.waitForExistence(timeout: 4), n)
            t.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap(); usleep(300_000) // on the picture, not its name
            XCTAssert(t.isSelected, "\(n) answers on its picture")
        }
        app.buttons["Doodles"].middle.tap(); usleep(300_000); app.snap("wallpaper")
        app.back(); usleep(500_000); app.back(); usleep(500_000)
        app.menu(0).tap(); app.chat("Maya Okafor").tap(); usleep(1_200_000); app.snap("chat-doodles")
        app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS 'Maya Okafor'")).firstMatch.tap(); usleep(900_000)
        app.open("Wallpaper")
        app.buttons["Waves"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap(); usleep(400_000)
        XCTAssert(app.buttons["Waves"].isSelected, "a background for one chat"); app.snap("wallpaper-chat")
    }

    func testNight() {
        let app = Demo.start()
        app.menu(2).tap(); app.open("Look and themes")
        app.buttons["Dark"].firstMatch.tap(); usleep(700_000); app.snap("night-0"); app.swipeUp(); usleep(500_000); app.snap("night-1"); app.open("Colors"); app.buttons["Orange"].middle.tap(); usleep(500_000); app.snap("night-colors")
        app.back(); usleep(600_000); app.back(); usleep(600_000)
        app.open("Bottom menu"); app.buttons["Floating"].firstMatch.tap(); usleep(600_000); app.snap("night-menu")
        app.back(); usleep(700_000); app.snap("night-settings")
        for (i, n) in [(0, "list"), (1, "updates"), (3, "communities")] { app.menu(i).tap(); usleep(700_000); app.snap("night-" + n) }
        app.menu(0).tap(); usleep(400_000); app.swipeUp(); usleep(800_000); app.snap("night-list-low"); app.swipeDown(); usleep(600_000)
        app.chat("Maya Okafor").tap(); usleep(1_200_000); app.snap("night-chat")
        app.textViews.firstMatch.tap(); usleep(900_000); app.snap("night-typing")
    }
}
