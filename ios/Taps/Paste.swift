import XCTest

/// Copying something elsewhere and pasting it into the message box, and the plus menu.
final class Paste: XCTestCase {
    private func box(_ app: XCUIApplication) -> XCUIElement {
        app.chat("Maya Okafor").tap()
        let f = app.textViews["Message"]
        XCTAssert(f.waitForExistence(timeout: 5), "the message box"); return f
    }
    /// Taps the box like a person: once for the keyboard, again for the menu.
    private func paste(_ app: XCUIApplication, _ f: XCUIElement, _ name: String) -> Bool {
        f.middle.tap(); usleep(900_000); f.middle.tap()
        let b = app.menuItems["Paste"].firstMatch
        let there = b.waitForExistence(timeout: 4); app.snap(name)
        if there { b.tap(); usleep(700_000) }
        return there
    }

    /// In view above the box, once the chat has come to rest.
    private func above(_ e: XCUIElement, _ f: XCUIElement) -> Bool {
        for _ in 0..<10 { if e.exists && e.frame.maxY < f.frame.minY + 2 { return true }; usleep(300_000) }
        return false
    }

    func testPhoto() {
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { c in UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 600, height: 400)) }
        let app = Demo.start(), f = box(app)
        XCTAssert(paste(app, f, "paste-photo-menu"), "Paste is offered for a photo")
        let caption = app.textViews["Add a caption"].exists ? app.textViews["Add a caption"] : app.textFields["Add a caption"]
        XCTAssert(caption.waitForExistence(timeout: 6) || app.staticTexts["Add a caption"].exists, "the photo opens, ready to send"); app.snap("paste-photo")
    }

    /// A GIF stays a GIF, and a picture copied from a web page (with its address) is still a picture.
    func testGif() {
        let gif = Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAAAAAAALAAAAAABAAEAAAIBRAA7")!
        UIPasteboard.general.items = [["com.compuserve.gif": gif, "public.url": URL(string: "https://example.com/a.gif")!]]
        let app = Demo.start(), f = box(app)
        XCTAssert(paste(app, f, "paste-gif-menu"), "Paste is offered for a GIF")
        XCTAssert(app.buttons["Close"].waitForExistence(timeout: 6) || app.buttons["Cancel"].exists || !f.isHittable, "it opens, ready to send"); app.snap("paste-gif")
    }

    func testFile() {
        UIPasteboard.general.setData(UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 200)).pdfData { $0.beginPage() }, forPasteboardType: "com.adobe.pdf")
        let app = Demo.start(), f = box(app)
        XCTAssert(paste(app, f, "paste-file-menu"), "Paste is offered for a file")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '.pdf'")).firstMatch.waitForExistence(timeout: 6), "it opens, ready to send"); app.snap("paste-file")
    }

    func testWords() {
        UIPasteboard.general.string = "See you at the harbour"
        let app = Demo.start(), f = box(app)
        XCTAssert(paste(app, f, "paste-words-menu"), "Paste is offered for words")
        XCTAssertEqual(f.value as? String, "See you at the harbour")
        let low = f.frame.height
        f.typeText(String(repeating: " and then some more words", count: 7)); usleep(500_000); app.snap("paste-tall")
        XCTAssertGreaterThan(f.frame.height, low + 30, "it grows with the words")
        app.buttons["Send"].firstMatch.tap(); usleep(900_000); app.snap("paste-sent")
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'See you at the harbour and then'")).firstMatch
        XCTAssert(sent.waitForExistence(timeout: 4) && sent.frame.maxY < f.frame.minY + 2 && sent.frame.maxY > 200, "the sent message is in view"); usleep(1_500_000); app.snap("paste-sent-later")
        XCTAssertEqual(f.value as? String, ""); XCTAssertEqual(f.frame.height, low, accuracy: 2, "and shrinks again")
        XCTAssert(app.keyboards.firstMatch.exists, "the keyboard stays for the next message")
        f.typeText("And a short one"); app.buttons["Send"].firstMatch.tap(); usleep(1_200_000); app.snap("paste-short")
        let short = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'And a short one'")).firstMatch
        XCTAssert(above(short, f), "a short one is in view too")
        app.swipeDown(); app.swipeDown(); usleep(900_000)
        f.middle.tap(); usleep(700_000); f.typeText("Sent from further up"); app.buttons["Send"].firstMatch.tap(); usleep(1_800_000); app.snap("paste-far")
        let far = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Sent from further up'")).firstMatch
        XCTAssert(above(far, f), "sending while reading older messages goes to what was sent")
    }

    func testPlus() {
        let app = Demo.start(), f = box(app)
        app.buttons["Attach"].tap(); usleep(900_000); app.snap("plus")
        for n in ["Photos", "Camera", "File", "Location", "Poll", "GIF", "More"] { XCTAssert(app.buttons[n].firstMatch.exists, n) }
        app.buttons["More"].firstMatch.tap(); usleep(900_000); app.snap("plus-more")
        for n in ["Contact", "Event", "Tell them when I arrive"] { XCTAssert(app.buttons[n].firstMatch.exists, n) }
        app.buttons["Event"].firstMatch.tap(); usleep(900_000); app.snap("plus-event")
        XCTAssertFalse(f.isHittable, "the event sheet is up")
    }
}
