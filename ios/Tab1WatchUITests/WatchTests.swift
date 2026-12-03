import XCTest

final class WatchTests: XCTestCase {
  private func start(scroll: Bool = true, largeText: Bool = false) throws -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--watch-ui-test"]
    if largeText {
      app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    }
    let stories = (0..<14).map { index in
      WatchHeadline(id: "story-\(index)", title: largeText && index == 0 ? "A long headline that wraps onto several lines on a small watch" : "Headline \(index)", source: "News", published: nil,
        detail: "Offline excerpt", media: index == 0 ? String(repeating: "a", count: 64) : nil)
    }
    let edition = WatchEdition(scope: "test", updated: nil, showRead: false, readWhenPassed: scroll,
      groups: [WatchGroup(id: "news", title: "News", candidates: stories.map(\.id), limit: 6, archive: stories.map(\.id))],
      stories: Dictionary(uniqueKeysWithValues: stories.map { ($0.id, $0) }), read: [])
    app.launchEnvironment["WATCH_EDITION"] = String(decoding: try JSONEncoder().encode(edition), as: UTF8.self)
    app.launchEnvironment["WATCH_MEDIA"] = #"{"article":"Offline full article"}"#
    app.launch()
    return app
  }
  private func row(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
    app.buttons["story-\(index)"]
  }
  func testOfflineReaderAndReadPersistence() throws {
    let app = try start()
    row(app, 0).tap()
    XCTAssertTrue(app.staticTexts["Offline excerpt"].exists)
    let full = app.buttons["Read full article"]
    if !full.isHittable { app.swipeUp() }
    full.tap()
    XCTAssertTrue(app.staticTexts["Offline full article"].exists)
    app.navigationBars.buttons.firstMatch.tap()
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertEqual(row(app, 0).value as? String, "Read")
    app.terminate()
    let fixture = app.launchEnvironment
    app.launchEnvironment = [:]
    app.launch()
    XCTAssertTrue(row(app, 1).waitForExistence(timeout: 5))
    XCTAssertFalse(row(app, 0).exists)
    app.terminate()
    app.launchEnvironment = fixture
    app.launchEnvironment["WATCH_KEEP_READS"] = "1"
    app.launch()
    XCTAssertTrue(row(app, 1).waitForExistence(timeout: 5))
    XCTAssertFalse(row(app, 0).exists)
    let more = app.buttons["More stories"]
    for _ in 0..<8 where !more.isHittable { app.swipeUp() }
    more.tap()
    XCTAssertTrue(row(app, 7).exists)
  }
  func testManualAndScrollRead() throws {
    let app = try start()
    row(app, 0).swipeLeft()
    app.buttons["Mark as read"].tap()
    XCTAssertEqual(row(app, 0).value as? String, "Read")
    for _ in 0..<3 { app.swipeUp() }
    for _ in 0..<5 where !row(app, 1).isHittable { app.swipeDown() }
    XCTAssertEqual(row(app, 1).value as? String, "Read")
  }
  func testLargeHeadlineWithScrollReadingDisabled() throws {
    let app = try start(scroll: false, largeText: true)
    for _ in 0..<3 { app.swipeUp() }
    for _ in 0..<8 where !row(app, 0).isHittable { app.swipeDown() }
    XCTAssertEqual(row(app, 0).value as? String, "Unread")
    row(app, 0).tap()
    XCTAssertTrue(app.staticTexts["A long headline that wraps onto several lines on a small watch"].exists)
  }

}
