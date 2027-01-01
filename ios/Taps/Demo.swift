import XCTest

/// The app, paired with a demo Mac full of made-up chats.
enum Demo {
    static func start(_ extra: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication(), home = NSTemporaryDirectory() + UUID().uuidString
        app.launchEnvironment = ["RELAY_PAIR": ProcessInfo.processInfo.environment["RELAY_PAIR"] ?? "", "RELAY_HOME": home].merging(extra) { $1 }
        app.launch()
        let ask = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Don’t Allow"]
        if ask.waitForExistence(timeout: 3) { ask.tap() }
        XCTAssert(app.cells.element(boundBy: 2).waitForExistence(timeout: 20), "the demo chats never appeared")
        return app
    }
}

extension XCUIApplication {
    func snap(_ name: String) {
        let d = ProcessInfo.processInfo.environment["RELAY_SHOTS"] ?? NSTemporaryDirectory()
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: d).appendingPathComponent(name + ".png"))
    }
}

extension XCUIApplication {
    func menu(_ t: Int) -> XCUIElement { buttons["menu-\(t)"].firstMatch }
    func chat(_ name: String) -> XCUIElement { cells.containing(.staticText, identifier: name).firstMatch }
    func back() { navigationBars.buttons.element(boundBy: 0).tap() }
}

extension XCUIElement {
    var middle: XCUICoordinate { coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
}
extension XCUIApplication {
    /// Taps a line by its words, scrolling to it first if needed.
    func open(_ words: String) {
        let b = descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ AND (elementType == %d OR elementType == %d)", words, XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.cell.rawValue)).firstMatch
        let t = staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
        func seen(_ e: XCUIElement) -> Bool { e.exists && e.frame.midY > 110 && e.frame.midY < frame.height - 110 }
        for i in 0..<10 where !seen(b) && !seen(t) { if i < 5 { swipeUp() } else { swipeDown() }; usleep(400_000) }
        (seen(b) ? b : t).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); usleep(700_000)
    }
}
