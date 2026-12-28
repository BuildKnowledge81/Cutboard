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
        XCTAssertEqual(order, "3.0 2.0 | blur 0.0-3.0")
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

    private func slide(row: CGFloat, down: CGFloat = 0, file: StaticString = #filePath, line: UInt = #line) {
        let before = time, was = order
        at(130, row).press(forDuration: 0.05, thenDragTo: at(10, row + down), withVelocity: 300, thenHoldForDuration: 0.3)
        sleep(2)
        XCTAssertGreaterThan(time, before + 0.8, "The timeline should have scrolled", file: file, line: line)
        XCTAssertEqual(order, was, "Nothing should have moved or changed", file: file, line: line)
    }

    func testSlidingOnAClipScrolls() { slide(row: clipRow) }
    func testSlantedSlideOnAClipScrolls() { slide(row: clipRow, down: 70) }
    func testSlidingOnASelectedClipScrolls() {
        at(90, clipRow).tap()
        XCTAssertTrue(app.buttons["Crop"].waitForExistence(timeout: 5))
        slide(row: clipRow)
    }
    func testSlidingOnASelectedBlurScrolls() {
        at(90, blurRow).tap()
        XCTAssertTrue(app.buttons["Follow"].waitForExistence(timeout: 5))
        slide(row: blurRow)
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
