import XCTest

final class StudioUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Synthwave, 120 BPM"].firstMatch.waitForExistence(timeout: 60))
        return app
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func wait(for identifier: String, toRead expected: String, in app: XCUIApplication) {
        let element = element(identifier, in: app)
        XCTAssertTrue(element.waitForExistence(timeout: 60), identifier)
        let predicate = NSPredicate { _, _ in element.value as? String == expected }
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 90)
        XCTAssertEqual(result, .completed, "\(identifier) reads \(element.value ?? "nothing"), not \(expected)")
    }

    @MainActor
    private func select(_ title: String, in app: XCUIApplication) {
        let button = app.buttons[title].firstMatch
        for _ in 0..<5 where !button.isHittable { app.scrollViews.firstMatch.swipeLeft() }
        button.tap()
    }

    @MainActor
    func testSynthwaveTempoKeyAndMatches() {
        let app = launch()
        wait(for: "tempo", toRead: "120.0 BPM", in: app)
        wait(for: "key", toRead: "C Major", in: app)
        let best = element("match-1", in: app)
        XCTAssertTrue(best.waitForExistence(timeout: 90))
        XCTAssertTrue(best.label.hasPrefix("Neon Highway"), best.label)
        XCTAssertTrue((best.value as? String ?? "").hasPrefix("CSLS"))

        let cosine = app.buttons["Cosine"].firstMatch
        for _ in 0..<5 where !cosine.isHittable { app.scrollViews.element(boundBy: app.scrollViews.count - 1).swipeUp() }
        cosine.tap()
        XCTAssertTrue((element("match-1", in: app).value as? String ?? "").hasPrefix("Cosine"))
    }

    @MainActor
    func testCalibrationToneReadsItsLevel() {
        let app = launch()
        select("1 kHz Calibration", in: app)
        wait(for: "momentary", toRead: "-18.0 LUFS", in: app)
        wait(for: "short-term", toRead: "-18.0 LUFS", in: app)
        wait(for: "integrated", toRead: "-18.0 LUFS", in: app)
        wait(for: "correlation", toRead: "+1.00", in: app)
        wait(for: "key", toRead: "No key", in: app)
    }

    @MainActor
    func testOutOfPhaseSignalIsFlagged() {
        let app = launch()
        select("Out-of-Phase Warning", in: app)
        wait(for: "correlation", toRead: "-1.00", in: app)
    }

    @MainActor
    func testWaterfallView() {
        let app = launch()
        let visualizer = element("visualizer", in: app)
        XCTAssertTrue(visualizer.waitForExistence(timeout: 60))
        XCTAssertEqual(visualizer.label, "Spectrogram")
        app.buttons["3D Waterfall"].firstMatch.tap()
        XCTAssertEqual(element("visualizer", in: app).label, "3D Waterfall")
        wait(for: "tempo", toRead: "120.0 BPM", in: app)
        XCTAssertFalse(element("error", in: app).exists)

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
