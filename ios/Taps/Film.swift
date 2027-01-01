import XCTest

/// Walks through the app with real taps, slowly enough to film.
final class Film: XCTestCase {
    func testWalk() {
        let app = Demo.start()
        sleep(2)
        app.snap("list")
        app.chat("Maya Okafor").tap(); usleep(1_800_000); app.snap("chat")
        app.back(); usleep(1_200_000)
        for (i, n) in [(1, "updates"), (4, "calls"), (3, "communities"), (2, "settings")] { app.menu(i).tap(); usleep(900_000); app.snap(n) }
        app.swipeUp(); usleep(700_000); app.snap("settings-low")
    }
}
