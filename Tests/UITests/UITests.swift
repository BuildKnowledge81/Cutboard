import XCTest

/// Real finger gestures on the timeline. The demo project is a 3 s clip, a 2 s clip and a blur on the first.
@MainActor
final class UITests: XCTestCase {
    private var app: XCUIApplication!
    private var timeline: XCUIElement { app.scrollViews["timeline"] }
    private var order: String { timeline.value as? String ?? "" }
    private let clipRow: CGFloat = 47, blurRow: CGFloat = 93

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-timelineDemo"]
        app.launch()
        XCTAssertTrue(timeline.waitForExistence(timeout: 40))
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(order, "3.0 2.0 | blur 0.0-2.0")
        XCTAssertEqual(time, 0)
    }

    private var time: Double {
        let parts = app.staticTexts["time"].label.split(separator: ":").compactMap { Double($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : -1
    }

    /// A point `x` right of the playhead and `y` down from the timeline's top.
    private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: x, dy: y))
    }

    private func slide(row: CGFloat, from x: CGFloat = 130, down: CGFloat = 0, file: StaticString = #filePath, line: UInt = #line) {
        let before = time, was = order
        at(x, row).press(forDuration: 0.05, thenDragTo: at(x - 120, row + down), withVelocity: 300, thenHoldForDuration: 0.3)
        sleep(2)
        XCTAssertGreaterThan(time, before + 0.8, "The timeline should have scrolled", file: file, line: line)
        XCTAssertEqual(order, was, "Nothing should have moved or changed", file: file, line: line)
    }

    /// Every setting must be reachable after opening More options.
    func testMoreOptionsCanBeReached() {
        at(130, clipRow).tap()
        app.buttons["Adjust"].tap()
        let more = app.buttons["More options"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        let panel = app.scrollViews["panel"], before = panel.frame.height
        more.tap()
        sleep(2)
        XCTAssertGreaterThan(panel.frame.height, before + 80, "The card should open higher")
        let last = app.buttons["Reset"]
        for _ in 0..<4 where !last.isHittable { panel.swipeUp() }
        XCTAssertTrue(last.isHittable, "The last setting should scroll into view")
        XCTAssertTrue(timeline.isHittable)
    }

    /// Tools live in one row that slides, and looks work without selecting a clip first.
    func testToolsAreInPlainSight() {
        app.buttons["Effects"].tap()
        XCTAssertTrue(app.buttons["Glitch"].waitForExistence(timeout: 10))
        app.buttons["Glitch"].tap()
        XCTAssertTrue(app.sliders["Strength"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Crop"].waitForExistence(timeout: 5), "The clip stays selected with its own tools")
        app.buttons["All tools"].tap()
        let tools = app.scrollViews["tools"]
        for _ in 0..<5 where !app.buttons["Back up"].isHittable { tools.swipeLeft() }
        XCTAssertTrue(app.buttons["Back up"].isHittable)
    }

    func testSlidingOnAClipScrolls() { slide(row: clipRow) }
    func testSlantedSlideOnAClipScrolls() { slide(row: clipRow, down: 70) }
    func testSlidingOnASelectedClipScrolls() {
        at(90, clipRow).tap()
        XCTAssertTrue(app.buttons["Crop"].waitForExistence(timeout: 5))
        slide(row: clipRow)
    }
    func testSlidingOnASelectedBlurScrolls() {
        at(60, blurRow).tap()
        XCTAssertTrue(app.buttons["Follow what's in the box"].waitForExistence(timeout: 5))
        slide(row: blurRow, from: 60)
    }
    func testSlidingOnAnUnselectedBlurScrolls() { slide(row: blurRow, from: 60) }

    func testHoldingASelectedBlurMovesIt() {
        at(60, blurRow).tap()
        XCTAssertTrue(app.buttons["Follow what's in the box"].waitForExistence(timeout: 5))
        at(60, blurRow).press(forDuration: 1, thenDragTo: at(90, blurRow), withVelocity: 100, thenHoldForDuration: 0.5)
        sleep(1)
        XCTAssertEqual(blur.start, 0.5, accuracy: 0.2); XCTAssertEqual(blur.end - blur.start, 2, accuracy: 0.11)
        XCTAssertEqual(time, 0, accuracy: 0.11)
    }

    func testBlurHandleTrims() {
        at(60, blurRow).tap()
        XCTAssertTrue(app.buttons["Follow what's in the box"].waitForExistence(timeout: 5))
        at(112, blurRow).press(forDuration: 0.05, thenDragTo: at(52, blurRow), withVelocity: 200, thenHoldForDuration: 0.3)
        sleep(1)
        XCTAssertEqual(blur.start, 0); XCTAssertEqual(blur.end, 1, accuracy: 0.3)
    }

    private var blur: (start: Double, end: Double) {
        let parts = (order.components(separatedBy: "blur ").last ?? "").split(separator: "-").compactMap { Double($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : (-1, -1)
    }

    func testSlowSlideOnAClipScrolls() {
        let was = order
        at(130, clipRow).press(forDuration: 0.05, thenDragTo: at(10, clipRow), withVelocity: 80, thenHoldForDuration: 0.3)
        sleep(1)
        XCTAssertGreaterThan(time, 0.8); XCTAssertEqual(order, was)
    }

    func testHoldingAClipPicksItUp() {
        at(60, clipRow).press(forDuration: 1, thenDragTo: at(170, clipRow + 10), withVelocity: 150, thenHoldForDuration: 1.5)
        sleep(1)
        XCTAssertTrue(order.hasPrefix("2.0 3.0"), order)
    }

    func testTrimHandleTrims() {
        at(90, clipRow).tap()
        XCTAssertTrue(app.buttons["Crop"].waitForExistence(timeout: 5))
        at(168, clipRow).press(forDuration: 0.05, thenDragTo: at(108, clipRow), withVelocity: 200, thenHoldForDuration: 0.3)
        sleep(1)
        let first = Double(order.split(separator: " ").first ?? "") ?? 0
        XCTAssertEqual(first, 2, accuracy: 0.3); XCTAssertEqual(time, 0, accuracy: 0.11)
    }
}
