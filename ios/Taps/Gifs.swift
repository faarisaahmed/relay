import XCTest

/// GIFs play by themselves, in the chat and full screen, and never stop.
final class Gifs: XCTestCase {
    /// How much of a picture changed.
    private func moved(_ a: XCUIScreenshot, _ b: XCUIScreenshot) -> Double {
        func dots(_ s: XCUIScreenshot) -> [UInt8] {
            var d = [UInt8](repeating: 0, count: 80 * 80 * 4)
            let g = CGContext(data: &d, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 320, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            g.draw(s.image.cgImage!, in: CGRect(x: 0, y: 0, width: 80, height: 80))
            return d
        }
        let (x, y) = (dots(a), dots(b))
        return Double(zip(x, y).filter { abs(Int($0) - Int($1)) > 40 }.count) / Double(x.count)
    }
    private func plays(_ e: XCUIElement) -> Int {
        var n = 0, last = e.screenshot()
        for _ in 0..<12 { usleep(270_000); let s = e.screenshot(); if moved(last, s) > 0.003 { n += 1 }; last = s }
        return n
    }

    func testPlays() {
        let app = Demo.start()
        app.swipeUp()
        app.open("Theo Marsh"); usleep(1_500_000)
        let g = app.buttons["GIF"].firstMatch
        XCTAssert(g.waitForExistence(timeout: 5)); app.snap("gif-chat")
        XCTAssertGreaterThan(plays(g), 7, "it keeps playing in the chat")
        g.middle.tap(); usleep(1_500_000); app.snap("gif-full")
        XCTAssertGreaterThan(plays(app.windows.firstMatch), 7, "and full screen")
        app.buttons["Close"].firstMatch.tap(); usleep(1_200_000)
        XCTAssertGreaterThan(plays(g), 7, "and again after closing it")
        XCUIDevice.shared.press(.home); sleep(2); app.activate(); usleep(1_500_000)
        XCTAssertGreaterThan(plays(g), 7, "and after coming back to the app"); app.snap("gif-back")
    }
}
