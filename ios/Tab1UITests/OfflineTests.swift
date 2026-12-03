import XCTest

final class LiveAccountTests: XCTestCase {
  private func launchLiveApp(accountMarker: Bool = false) throws -> XCUIApplication {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["TAB1_LIVE_ACCOUNT"] == "1",
                      "Set TEST_RUNNER_TAB1_LIVE_ACCOUNT=1 to check the deployed provider configuration.")
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", "https://tab1.net", "-automatic", "NO"]
    if accountMarker { app.launchArguments += ["-tab1.accountActive", "YES"] }
    app.launch()
    return app
  }
  func testSignOutFromHomeMenu() throws {
    let app = try launchLiveApp(accountMarker: true)
    let menu = app.buttons["Account menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 20))
    menu.tap()
    XCTAssertTrue(app.buttons["Account settings"].exists)
    app.buttons["Sign out"].tap()
    let profile = app.buttons["Sign in or create an account"]
    XCTAssertTrue(profile.waitForExistence(timeout: 30))
    profile.tap()
    XCTAssertTrue(app.buttons["Continue with Google"].waitForExistence(timeout: 15))
    XCTAssertFalse(app.buttons["Clear signed-out account"].exists)
  }
  func testExpiredSessionReturnsToProvidersInSettings() throws {
    let app = try launchLiveApp(accountMarker: true)
    let menu = app.buttons["Account menu"]
    XCTAssertTrue(menu.waitForExistence(timeout: 20))
    menu.tap()
    app.buttons["Account settings"].tap()
    XCTAssertTrue(app.navigationBars["Account"].exists)
    XCTAssertTrue(app.buttons["Continue with Google"].waitForExistence(timeout: 30))
    XCTAssertTrue(app.buttons["account-apple"].exists)
    XCTAssertFalse(app.buttons["Clear signed-out account"].exists)
  }
  func testQRPairingAvailable() throws {
    let app = try launchLiveApp()
    let settings = app.tabBars.buttons["Settings"]
    XCTAssertTrue(settings.waitForExistence(timeout: 15))
    settings.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    XCTAssertTrue(app.buttons["Connect website"].isEnabled)
    XCTAssertTrue(app.buttons["Account"].exists)
  }
  func testHomeSignInPopover() throws {
    let app = try launchLiveApp()
    let profile = app.buttons["Sign in or create an account"]
    XCTAssertTrue(profile.waitForExistence(timeout: 15))
    XCTAssertTrue(profile.isHittable)
    profile.tap()
    let google = app.buttons["Continue with Google"]
    XCTAssertTrue(google.waitForExistence(timeout: 45))
    XCTAssertTrue(google.isEnabled)
    XCTAssertFalse(app.navigationBars["Account"].exists)
    XCTAssertLessThan(google.frame.maxY, app.frame.midY)
    let apple = app.buttons["account-apple"]
    XCTAssertTrue(apple.waitForExistence(timeout: 10))
    XCTAssertEqual(apple.frame.height, google.frame.height, accuracy: 1)
    XCTAssertEqual(apple.frame.width, google.frame.width, accuracy: 1)
    let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: apple)
    XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
  }
}

final class OfflineTests: XCTestCase {
  override func setUp() {
    super.setUp()
    continueAfterFailure = false
  }
  private func configureDownloads(failures: Int, status: Int, long: Bool = false) throws {
    XCUIApplication().terminate()
    let done = expectation(description: "Configure downloads")
    var request = URLRequest(url: URL(string: "http://localhost:3068/test/downloads")!)
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "failures": failures, "status": status, "long": long,
    ])
    URLSession.shared.dataTask(with: request) { _, response, error in
      XCTAssertNil(error)
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
      done.fulfill()
    }.resume()
    wait(for: [done], timeout: 10)
  }
  private func launchReader(server: String = "http://localhost:3068", extraArguments: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", server, "-automatic", "NO",
    ]
    app.launchArguments += extraArguments
    app.launch()
    let headline = app.staticTexts["A story ready for the journey"]
    XCTAssertTrue(headline.waitForExistence(timeout: 45))
    headline.firstMatch.tap()
    return app
  }
  func testPendingSummaryEnablesAutomaticallyInReader() {
    let app = launchReader(server: "http://localhost:3068/pending-summary")
    let pending = app.buttons["Summary"].firstMatch
    XCTAssertTrue(pending.waitForExistence(timeout: 5))
    XCTAssertFalse(pending.isEnabled)
    let ready = app.segmentedControls.buttons["Summary"]
    XCTAssertTrue(ready.waitForExistence(timeout: 30))
    ready.tap()
    XCTAssertTrue(app.staticTexts["AI discussion summary"].waitForExistence(timeout: 5))
  }
  func testPublisherExcerptAndDiscussionOffline() throws {
    let app = launchReader(extraArguments: ["-AppleInterfaceStyle", "Dark",
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"])
    app.segmentedControls.buttons["Summary"].tap()
    XCTAssertTrue(app.staticTexts["Publisher excerpt"].waitForExistence(timeout: 10))
    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:9", "-automatic", "NO"]
    app.launch()
    let summary = app.buttons["Summary"].firstMatch
    XCTAssertTrue(summary.waitForExistence(timeout: 20))
    summary.tap()
    XCTAssertTrue(app.staticTexts["The publisher’s original words."].waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["• Readers compared the two routes."].exists)
  }
  func testTemporaryFailureRetriesAutomatically() throws {
    try configureDownloads(failures: 1, status: 503)
    let app = launchReader()
    app.buttons["retry-download"].tap()
    XCTAssertTrue(app.staticTexts["Retry queued automatically…"].waitForExistence(timeout: 20))
    XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 120))
    XCTAssertFalse(app.staticTexts["Fixture article unavailable"].exists)
  }
  func testDownloadProgressAcrossTabs() throws {
    try configureDownloads(failures: 2, status: 503)
    let app = launchReader(extraArguments: [
      "-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName",
      "UICTContentSizeCategoryAccessibilityXXL",
    ])
    app.buttons["retry-download"].tap()
    app.navigationBars.buttons.firstMatch.tap()
    let progress = app.descendants(matching: .any)["download-progress"].firstMatch
    XCTAssertTrue(progress.waitForNonExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["cards-updated"].label.contains("0 downloaded"))
    XCTAssertFalse(app.staticTexts["cards-updated"].label.contains("pending"))
    app.tabBars.buttons["Stories"].tap()
    app.buttons["Download details"].tap()
    let queued = app.descendants(matching: .any)["queued-retries"].firstMatch
    XCTAssertTrue(queued.waitForExistence(timeout: 10))
    XCTAssertEqual(queued.label, "1 file queued for automatic retry")
    XCTAssertFalse(progress.exists)
    XCTAssertTrue(progress.waitForExistence(timeout: 120))
    let complete = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label == %@ AND value == %@", "Downloads complete", "3 of 3 downloaded"),
      object: progress)
    XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 120), .completed)
    app.tabBars.buttons["Stories"].tap()
    XCTAssertFalse(progress.exists)
    XCTAssertTrue(app.staticTexts["cards-updated"].label.contains("1 downloaded · last just now"))
  }
  func testOnlyImagePendingAppearsInDownloads() throws {
    try configureDownloads(failures: 0, status: 503)
    let app = launchReader(server: "http://localhost:3068/slow-image")
    app.buttons["retry-download"].tap()
    app.navigationBars.buttons.firstMatch.tap()
    let status = app.staticTexts["cards-updated"]
    let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS '1 downloaded'"), object: status)
    XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
    XCTAssertFalse(status.label.contains("pending"))
    XCTAssertFalse(app.descendants(matching: .any)["download-progress"].firstMatch.exists)
    app.tabBars.buttons["Stories"].tap()
    app.buttons["Download details"].tap()
    XCTAssertEqual(app.staticTexts["pending-images"].label, "1 image pending")
  }
  func testPermanentFailureHasManualRetry() throws {
    try configureDownloads(failures: 1, status: 422)
    let app = launchReader(extraArguments: [
      "-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName",
      "UICTContentSizeCategoryXXXL",
    ])
    app.buttons["retry-download"].tap()
    let retry = app.buttons["Retry download"]
    XCTAssertTrue(retry.waitForExistence(timeout: 20))
    XCTAssertTrue(app.staticTexts["Fixture article unavailable"].exists)
    XCTAssertTrue(retry.isHittable)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "Retry download in Dark Mode with large text"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertEqual(app.staticTexts["cards-updated"].label, "Cards updated · 0 downloaded")
    app.staticTexts["A story ready for the journey"].firstMatch.tap()
    retry.tap()
    XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 30))
    XCTAssertFalse(app.staticTexts["Fixture article unavailable"].exists)
  }
  func testBulkRetryFromDownloads() throws {
    try configureDownloads(failures: 1, status: 422)
    let app = launchReader()
    app.buttons["retry-download"].tap()
    XCTAssertTrue(app.buttons["Retry download"].waitForExistence(timeout: 20))
    app.tabBars.buttons["Stories"].tap()
    app.buttons["Download details"].tap()
    app.buttons["Download failures"].tap()
    let retry = app.buttons["retry-failed-downloads"]
    XCTAssertTrue(retry.isEnabled)
    retry.tap()
    let finished = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false OR enabled == false"), object: retry)
    XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 30), .completed)
    app.tabBars.buttons["Stories"].tap()
    app.staticTexts["A story ready for the journey"].firstMatch.tap()
    XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 30))
  }
  func testOfflineImagesUnicodeAndOriginalLink() throws {
    try configureDownloads(failures: 0, status: 503)
    let app = launchReader()
    app.buttons["retry-download"].tap()
    let quote = "A journalist’s café report — £20, José and “quoted words”."
    XCTAssertTrue(app.webViews.staticTexts[quote].waitForExistence(timeout: 30))
    let finished = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.staticTexts["Downloading…"])
    XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 30), .completed)
    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:9", "-automatic", "NO"]
    app.launch()
    let headline = app.staticTexts["A story ready for the journey"]
    XCTAssertTrue(headline.waitForExistence(timeout: 20))
    headline.firstMatch.tap()
    XCTAssertTrue(app.webViews.staticTexts[quote].waitForExistence(timeout: 20))
    XCTAssertTrue(app.webViews.images["Offline test photograph"].exists)
    let original = app.webViews.links["Open original in browser"]
    if !original.isHittable { app.swipeUp() }
    XCTAssertTrue(original.isHittable)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "Offline image, UTF-8 text and original link"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    original.tap()
    XCTAssertTrue(
      XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").wait(
        for: .runningForeground, timeout: 15))
  }
  func testLongArticleTimelineAndStableScroll() throws {
    try configureDownloads(failures: 0, status: 503, long: true)
    let app = launchReader()
    app.buttons["retry-download"].tap()
    let jump = app.webViews.links.matching(
      NSPredicate(format: "label CONTAINS %@", "Jump to final update")
    ).firstMatch
    XCTAssertTrue(jump.waitForExistence(timeout: 45))
    let timeline = XCTAttachment(screenshot: app.screenshot())
    timeline.name = "Compact offline timeline on 2000-block article"
    timeline.lifetime = .keepAlways
    add(timeline)
    jump.tap()
    let end = app.webViews.otherElements["Final update reached"]
    XCTAssertTrue(end.waitForExistence(timeout: 20))
    XCTAssertTrue(end.isHittable)
    let wasSaved = app.buttons["Unsave"].exists
    app.buttons[wasSaved ? "Unsave" : "Save"].tap()
    let toggled = app.buttons[wasSaved ? "Save" : "Unsave"]
    XCTAssertTrue(toggled.waitForExistence(timeout: 10))
    XCTAssertTrue(end.isHittable, "Library changes must not reload or reset the reader")
    for _ in 0..<6 { app.webViews.firstMatch.swipeDown(velocity: .fast) }
    XCTAssertTrue(toggled.isHittable)
    XCTAssertTrue(app.webViews.firstMatch.exists)
  }
  func testStoriesRecoverWithoutPullingToRefresh() {
    let app = XCUIApplication()
    let server = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server",
                           server + "/retry-once/" + UUID().uuidString, "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(app.staticTexts["Couldn’t update stories. Retrying automatically…"].waitForExistence(timeout: 6))
    XCTAssertTrue(app.staticTexts["A story ready for the journey"].firstMatch.waitForExistence(timeout: 20))
  }
  func testSlowPullRefreshContinuesAcrossTabs() {
    let app = XCUIApplication()
    let server = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", server + "/slow-refresh", "-automatic", "NO"]
    app.launch()
    let updated = app.staticTexts["cards-updated"]
    XCTAssertTrue(updated.waitForExistence(timeout: 25))
    XCTAssertEqual(updated.label, "Cards updated · 0 downloaded")
    let scroll = app.scrollViews.firstMatch
    let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
    let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
    start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.2)
    XCTAssertTrue(app.staticTexts["Updating stories…"].waitForExistence(timeout: 4))
    app.tabBars.buttons["Stories"].tap()
    app.buttons["Download details"].tap()
    XCTAssertTrue(updated.waitForExistence(timeout: 15))
    app.tabBars.buttons["Stories"].tap()
    XCTAssertTrue(updated.exists)
    XCTAssertFalse(app.staticTexts["cancelled"].exists)
  }
  @MainActor func testReopeningWithStalledConnectionKeepsCachedLibraryInteractive() async throws {
    let base = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    let server = base + "/stalled-resume/" + UUID().uuidString
    @Sendable func connections(_ action: String? = nil) async throws -> Set<Int> {
      var request = URLRequest(url: URL(string: server + "/test")!)
      if let action {
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode([action: true])
      }
      let (data, _) = try await URLSession.shared.data(for: request)
      return try JSONDecoder().decode(Set<Int>.self, from: data)
    }

    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server,
                           "-automatic", "YES", "-showReadStories", "YES", "-readWhenPassed", "NO"]
    app.launch()
    let headline = app.staticTexts["A story ready for the journey"].firstMatch
    XCTAssertTrue(headline.waitForExistence(timeout: 20))
    headline.tap()
    let body = app.webViews.staticTexts["Offline reading works even when the connection disappears."]
    XCTAssertTrue(body.waitForExistence(timeout: 30))
    app.navigationBars.buttons.element(boundBy: 0).tap()

    _ = try await connections("stall")
    addTeardownBlock { _ = try await connections("release") }
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
    var held = try await connections()
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while held.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(100))
      held = try await connections()
    }
    XCTAssertFalse(held.isEmpty, "A request must already be stalled before reopening")
    app.activate()
    app.scrollViews.firstMatch.swipeUp()
    app.scrollViews.firstMatch.swipeDown()
    headline.tap()
    XCTAssertTrue(body.waitForExistence(timeout: 3))
    let save = app.buttons["Save"]
    let wasSaved = !save.exists
    (wasSaved ? app.buttons["Unsave"] : save).tap()
    XCTAssertTrue((wasSaved ? save : app.buttons["Unsave"]).exists)
    app.tabBars.buttons["Settings"].tap()
    XCTAssertTrue(app.navigationBars["Settings"].exists)
    app.tabBars.buttons["Stories"].tap()
    XCTAssertTrue(body.exists, "The cached reader should retain its place across tab changes")
    let stillHeld = try await connections()
    XCTAssertFalse(held.isDisjoint(with: stillHeld), "Interactions must finish before the stalled request returns")
  }

  func testHomeWithoutCacheWhenServerIsUnavailable() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", "http://localhost:9", "-automatic", "NO",
      "-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName",
      "UICTContentSizeCategoryXXXL",
    ]
    app.launch()
    let emptyState = app.staticTexts["Your day, in one place"]
    XCTAssertTrue(emptyState.waitForExistence(timeout: 15))
    XCTAssertTrue(emptyState.isHittable)
    XCTAssertTrue(app.buttons["home-search-button"].isHittable)
  }
  func testForecastDaySelection() {
    let app = XCUIApplication()
    let server = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", server, "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(app.staticTexts["A story ready for the journey"].firstMatch.waitForExistence(timeout: 30))
    app.buttons["Weather"].tap()
    XCTAssertTrue(app.staticTexts["Beckenham"].waitForExistence(timeout: 10))
    let options = app.buttons["Forecast options"]
    XCTAssertLessThanOrEqual(options.frame.maxY, app.staticTexts["Beckenham"].frame.minY)
    let yesterday = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Yesterday,'")).firstMatch
    let today = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Today,'")).firstMatch
    XCTAssertTrue(yesterday.exists)
    XCTAssertLessThan(yesterday.frame.maxX, today.frame.minX)
    XCTAssertTrue(today.isSelected)
    let screenshot = XCTAttachment(screenshot: app.screenshot())
    screenshot.name = "Today’s forecast"
    screenshot.lifetime = .keepAlways
    add(screenshot)
    let tomorrow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Tomorrow,'")).firstMatch
    yesterday.tap()
    XCTAssertTrue(yesterday.isSelected)
    tomorrow.tap()
    XCTAssertTrue(tomorrow.isSelected)
    XCTAssertTrue(app.staticTexts["Hour by hour"].exists)
    app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Today,'")).firstMatch.tap()
    XCTAssertTrue(app.staticTexts["Today’s outlook"].exists)
  }

  func testHomeSearchOpensAndCancels() throws {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", "http://localhost:3068", "-automatic", "NO",
    ]
    app.launch()
    let headline = app.staticTexts["A story ready for the journey"]
    XCTAssertTrue(headline.waitForExistence(timeout: 45))
    let field = app.textFields["home-search-field"]
    XCTAssertFalse(field.exists)
    let searchButton = app.buttons["home-search-button"]
    XCTAssertTrue(searchButton.isHittable)
    XCTAssertTrue(app.buttons["Weather"].isHittable)
    searchButton.tap()
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    field.typeText("Journey story 9")
    XCTAssertTrue(app.staticTexts["Journey story 9"].exists)
    XCTAssertFalse(headline.exists)
    app.buttons["Cancel"].tap()
    XCTAssertFalse(field.exists)
    XCTAssertTrue(headline.exists)
    XCTAssertTrue(searchButton.isHittable)
  }
  func testAppOnlyTopicsPersist() throws {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", "http://localhost:3068", "-automatic", "NO",
    ]
    app.launch()
    XCTAssertTrue(app.staticTexts["A story ready for the journey"].waitForExistence(timeout: 45))
    app.tabBars.buttons["Settings"].tap()
    app.buttons["App-only topics"].tap()
    let toggle = app.switches["app-topic-science"]
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
    XCTAssertEqual(toggle.value as? String, "1")
    app.navigationBars.buttons.firstMatch.tap()
    app.tabBars.buttons["Stories"].tap()
    XCTAssertTrue(app.staticTexts["App-only science story"].waitForExistence(timeout: 15))
    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:3068", "-automatic", "NO"]
    app.launch()
    app.tabBars.buttons["Settings"].tap()
    app.buttons["App-only topics"].tap()
    XCTAssertTrue(toggle.waitForExistence(timeout: 10))
    XCTAssertEqual(toggle.value as? String, "1")
  }
  func testMoreStoriesExpandsInPlaceWithCustomBatchSize() throws {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-showReadStories", "YES",
                           "-moreStoriesCount", "1", "-server", "http://localhost:3068/dated-stories", "-automatic", "NO"]
    app.launch()
    let more = app.buttons["more-fixture"]
    let first = app.staticTexts["A story ready for the journey"]
    let eighth = app.staticTexts["Journey story 8"]
    let ninth = app.staticTexts["Journey story 9"]
    let oldest = app.staticTexts["Earlier report"]
    XCTAssertTrue(more.waitForExistence(timeout: 45))
    XCTAssertFalse(eighth.exists)
    for next in [eighth, ninth, oldest] {
      XCTAssertFalse(next.exists)
      for _ in 0..<5 where !more.isHittable { app.swipeUp() }
      more.tap()
      XCTAssertTrue(next.waitForExistence(timeout: 5))
      XCTAssertTrue(first.exists)
      XCTAssertTrue(app.tabBars.buttons["Stories"].isSelected)
    }
    XCTAssertFalse(more.exists)
    try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription])
    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:9",
                           "-automatic", "NO", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    app.launch()
    XCTAssertTrue(first.waitForExistence(timeout: 8))
    for _ in 0..<12 where !more.isHittable { app.swipeUp() }
    more.tap()
    XCTAssertTrue(oldest.waitForExistence(timeout: 5))
    for _ in 0..<8 where !oldest.isHittable { app.swipeUp() }
    XCTAssertTrue(oldest.isHittable)
    for _ in 0..<12 where !first.isHittable { app.swipeDown(velocity: .fast) }
    XCTAssertTrue(first.isHittable)
    try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription])
  }

  func testDefaultExpansionAndReadingSetting() throws {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-showReadStories", "YES", "-readWhenPassed", "NO", "-AppleInterfaceStyle", "Dark"]
    app.launch()
    let more = app.buttons["more-fixture"]
    XCTAssertTrue(more.waitForExistence(timeout: 30))
    more.tap()
    XCTAssertTrue(app.staticTexts["Journey story 20"].exists)
    XCTAssertFalse(app.staticTexts["Journey story 21"].exists)
    app.tabBars.buttons["Settings"].tap()
    let stepper = app.steppers.firstMatch
    for _ in 0..<8 where !stepper.isHittable { app.swipeUp() }
    XCTAssertTrue(stepper.label.contains("20"))
    stepper.buttons["Increment"].tap()
    XCTAssertTrue(stepper.label.contains("21"))
    app.tabBars.buttons["Stories"].tap()
    for _ in 0..<15 where !more.isHittable { app.swipeUp() }
    more.tap()
    XCTAssertTrue(app.staticTexts["Journey story 41"].exists)
    XCTAssertFalse(app.staticTexts["Journey story 42"].exists)
    app.tabBars.buttons["Settings"].tap()
    stepper.buttons["Decrement"].tap()
  }

  func testHackerNewsBackfillsReadSlotsAndOpensItsOwnOverflow() {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString + "/hn-coverage"
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-showReadStories", "NO", "-readWhenPassed", "NO"]
    app.launch()
    let more = app.buttons["more-hacker-news"]
    XCTAssertTrue(more.waitForExistence(timeout: 30))
    XCTAssertFalse(app.staticTexts["HN headline 4"].exists)
    for number in 5...12 { XCTAssertTrue(app.staticTexts["HN headline " + String(number)].exists) }
    more.tap()
    let next = app.staticTexts["HN headline 13"]
    for _ in 0..<4 where !next.isHittable { app.swipeUp() }
    XCTAssertTrue(next.isHittable)
    XCTAssertTrue(app.staticTexts["HN headline 12"].exists)
    XCTAssertFalse(app.staticTexts["Older technology report"].isHittable)
    next.tap()
    app.navigationBars.buttons.firstMatch.tap()
    XCTAssertTrue(next.waitForExistence(timeout: 5))
    XCUIDevice.shared.press(.home)
    app.activate()
    XCTAssertTrue(next.waitForNonExistence(timeout: 8))
    XCTAssertTrue(app.staticTexts["HN headline 14"].isHittable)
  }

  func testLatestMarksStoryAtHeaderEdge() { checkHeaderEdge(archive: false) }
  func testAllStoriesMarksStoryAtHeaderEdge() { checkHeaderEdge(archive: true) }

  private func checkHeaderEdge(archive: Bool) {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString + "/header-edge"
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-readWhenPassed", "YES", "-showReadStories", "NO"]
    app.launch()
    let title = archive ? "Journey story 2" : "Journey story 1"
    XCTAssertTrue(app.staticTexts["Journey story 1"].waitForExistence(timeout: 30))
    if archive { app.buttons["more-fixture"].tap() }
    let row = app.buttons.containing(.staticText, identifier: title).firstMatch
    let actions = app.buttons[archive ? "102 comments" : "101 comments"]
    XCTAssertTrue(actions.waitForExistence(timeout: 5))
    if !archive {
      actions.tap()
      app.navigationBars.buttons.firstMatch.tap()
      XCTAssertTrue(actions.waitForExistence(timeout: 5))
    }
    let bar = app.navigationBars.firstMatch
    let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.78))
    // Stop on both sides of the real navigation bar, including its collapsed height.
    func moveBottom(to distance: CGFloat) {
      for _ in 0..<6 {
        let delta = actions.frame.maxY - bar.frame.maxY - distance
        if abs(delta) <= 3 { break }
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -delta - (delta > 0 ? 10 : -10))),
                    withVelocity: .slow, thenHoldForDuration: 0.4)
      }
    }
    moveBottom(to: 9)
    XCTAssertGreaterThan(actions.frame.maxY, bar.frame.maxY)
    XCTAssertEqual(row.value as? String, "Unread")
    moveBottom(to: -5)
    XCTAssertLessThanOrEqual(actions.frame.maxY, bar.frame.maxY)
    XCTAssertGreaterThan(actions.frame.maxY, bar.frame.maxY - 20)
    XCTAssertEqual(row.value as? String, "Read")
  }

  func testLatestScrollGreysHeadlinesUntilPullToRefresh() {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString + "/hn-coverage"
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-showReadStories", "NO", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    app.launch()
    let first = app.buttons.containing(.staticText, identifier: "HN headline 5").firstMatch
    XCTAssertTrue(first.waitForExistence(timeout: 30))
    let scroll = app.scrollViews.firstMatch
    scroll.swipeUp(velocity: .fast)
    scroll.swipeDown(velocity: .fast)
    XCTAssertEqual(first.value as? String, "Read")
    scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
      .press(forDuration: 0.1, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)))
    XCTAssertTrue(first.waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["HN headline 13"].exists)
  }

  func testCommentsStayUnreadAndSummaryCompletesLatest() {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(app.buttons["Filter stories"].waitForExistence(timeout: 15))
    app.buttons["Filter stories"].tap()
    app.buttons["Unread only"].tap()
    let comments = app.buttons["1 comment"].firstMatch
    XCTAssertTrue(comments.waitForExistence(timeout: 30))
    comments.tap()
    XCTAssertTrue(app.segmentedControls.buttons["Comments"].isSelected)
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(comments.waitForExistence(timeout: 5))
    app.buttons["Summary"].firstMatch.tap()
    XCTAssertTrue(app.segmentedControls.buttons["Summary"].isSelected)
    app.navigationBars.buttons.element(boundBy: 0).tap()
    let more = app.buttons["more-fixture"]
    XCTAssertTrue(more.waitForExistence(timeout: 5))
    XCTAssertTrue(comments.exists)
    XCTAssertEqual(app.buttons.containing(.staticText, identifier: "A story ready for the journey").firstMatch.value as? String, "Read")
    more.tap()
    XCTAssertTrue(app.tabBars.buttons["Stories"].isSelected)
    XCTAssertTrue(app.staticTexts["Journey story 1"].waitForExistence(timeout: 5))
    app.tabBars.buttons["Saved"].tap()
    app.tabBars.buttons["Stories"].tap()
    XCTAssertFalse(comments.exists)
    XCTAssertTrue(app.staticTexts["Journey story 1"].exists)
    app.buttons["Filter stories"].tap()
    app.buttons["Read and unread"].tap()
    XCTAssertTrue(comments.waitForExistence(timeout: 5))
  }
  @MainActor func testScrollMarksPassedArchiveStoriesAndFilterRestoresThem() async throws {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString + "/tiny-batches"
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    app.launch()
    XCTAssertTrue(app.buttons["more-fixture"].waitForExistence(timeout: 30))
    app.buttons["Filter stories"].tap()
    app.buttons["Unread only"].tap()
    app.buttons["more-fixture"].tap()
    let first = app.staticTexts["Journey story 1"]
    XCTAssertTrue(first.waitForExistence(timeout: 5))
    app.scrollViews.firstMatch.swipeUp()
    app.scrollViews.firstMatch.swipeDown(velocity: .fast)
    XCTAssertTrue(first.isHittable)
    XCTAssertEqual(app.buttons.containing(.staticText, identifier: "Journey story 1").firstMatch.value as? String, "Read")
    struct State: Decodable {
      struct Item: Decodable { let read: Bool }
      let reading: [String: Item]
    }
    let sync = URL(string: server + "/api/companion/sync")!
    var read = Set<String>()
    for _ in 0..<20 {
      let (data, _) = try await URLSession.shared.data(from: sync)
      read = Set(try JSONDecoder().decode(State.self, from: data).reading.filter { $0.value.read }.keys)
      if read.contains("https://example.org/journey/0") { break }
      try await Task.sleep(for: .milliseconds(200))
    }
    XCTAssertTrue(read.contains("https://example.org/journey/0"))
    XCTAssertFalse(read.contains("https://example.org/journey/54"))
    let scroll = app.scrollViews.firstMatch
    scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
      .press(forDuration: 0.1, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)))
    XCTAssertTrue(first.waitForNonExistence(timeout: 5))
    app.buttons["Filter stories"].tap()
    app.buttons["Read and unread"].tap()
    app.scrollViews.firstMatch.swipeDown(velocity: .fast)
    XCTAssertTrue(first.isHittable)
  }

  func testScrollingDisabledKeepsPassedHeadlinesUnread() {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-readWhenPassed", "NO", "-showReadStories", "NO"]
    app.launch()
    let more = app.buttons["more-fixture"]
    XCTAssertTrue(more.waitForExistence(timeout: 30))
    more.tap()
    let first = app.staticTexts["Journey story 1"]
    XCTAssertTrue(first.isHittable)
    app.scrollViews.firstMatch.swipeUp()
    XCTAssertFalse(first.isHittable)
    app.scrollViews.firstMatch.swipeDown(velocity: .fast)
    XCTAssertTrue(first.isHittable)
  }

  func testReadingSettingsAndOfflineHistory() {
    let app = XCUIApplication()
    let server = "http://localhost:3068/reading-test/" + UUID().uuidString
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "NO"]
    app.launch()
    let article = app.staticTexts["A story ready for the journey"].firstMatch
    XCTAssertTrue(article.waitForExistence(timeout: 30))
    app.buttons["Filter stories"].tap()
    app.buttons["Unread only"].tap()

    func changeOpeningSetting(to enabled: Bool) {
      app.tabBars.buttons["Settings"].tap()
      let toggle = app.switches["Mark as read when opened"]
      for _ in 0..<5 where !toggle.isHittable { app.swipeUp() }
      XCTAssertTrue(toggle.isHittable)
      if toggle.value as? String != (enabled ? "1" : "0") {
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
      }
      app.tabBars.buttons["Stories"].tap()
    }

    changeOpeningSetting(to: false)
    article.tap()
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(article.waitForExistence(timeout: 5))
    changeOpeningSetting(to: true)
    article.tap()
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(app.buttons["more-fixture"].waitForExistence(timeout: 5))
    app.terminate()
    app.launchArguments = ["--ui-testing", "-server", "http://localhost:9", "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(app.staticTexts["Journey story 1"].waitForExistence(timeout: 10))
    XCTAssertFalse(article.exists)
    app.buttons["Filter stories"].tap()
    app.buttons["Read and unread"].tap()
    XCTAssertTrue(article.waitForExistence(timeout: 5))
  }

  func testCommentsLinkRefreshAndOfflineRelaunch() {
    let app = XCUIApplication()
    let server = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", server, "-automatic", "NO",
                           "-AppleInterfaceStyle", "Dark", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
    app.launch()
    let comments = app.buttons["1 comment"].firstMatch
    XCTAssertTrue(comments.waitForExistence(timeout: 30))
    XCTAssertTrue(app.descendants(matching: .any)["story-age-3h"].firstMatch.exists)
    comments.tap()
    XCTAssertTrue(app.staticTexts["A thoughtful offline reply."].waitForExistence(timeout: 30))
    app.buttons["Refresh comments"].tap()
    let updated = app.staticTexts["A freshly updated reply."]
    XCTAssertTrue(updated.waitForExistence(timeout: 30))
    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:9", "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(comments.waitForExistence(timeout: 15))
    comments.tap()
    XCTAssertTrue(updated.waitForExistence(timeout: 15))
    XCTAssertTrue(app.staticTexts["2 comments saved"].exists)
    let guide = app.descendants(matching: .any).matching(
      NSPredicate(format: "label == %@", "Discussion guide")
    ).firstMatch
    XCTAssertTrue(guide.isHittable)
    guide.tap()
    XCTAssertTrue(XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
      .wait(for: .runningForeground, timeout: 15))
  }
  func testInteractionsDuringAutomaticDownloads() throws {
    try configureDownloads(failures: 0, status: 503)
    let app = XCUIApplication()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server",
                           "http://localhost:3068/busy-library", "-automatic", "YES"]
    app.launch()
    let progress = app.descendants(matching: .any)["download-progress"].firstMatch
    XCTAssertTrue(progress.waitForExistence(timeout: 20))
    let options = XCTMeasureOptions()
    options.iterationCount = 1
    measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTClockMetric()], options: options) {
      XCTAssertTrue(progress.exists, "The interaction must start with downloads active")
      app.scrollViews.firstMatch.swipeUp()
      app.scrollViews.firstMatch.swipeDown()
    }
    app.buttons["home-search-button"].tap()
    let field = app.textFields["home-search-field"]
    XCTAssertTrue(field.waitForExistence(timeout: 3))
    field.typeText("Section 4 story 2")
    XCTAssertTrue(app.staticTexts["Section 4 story 2"].exists)
    app.buttons["Cancel"].tap()
    app.tabBars.buttons["Stories"].tap()
    app.buttons["Download details"].tap()
    let finished = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "label == %@", "Downloads complete"), object: progress)
    XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 150), .completed)
  }

  func testDownloadThenColdLaunchOffline() throws {
    let app = XCUIApplication()
    app.launchArguments = [
      "--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", "http://localhost:3068", "-automatic", "YES",
    ]
    app.launch()
    let headline = app.staticTexts["A story ready for the journey"]
    XCTAssertTrue(headline.waitForExistence(timeout: 45))
    app.tabBars.buttons["Stories"].tap()
    app.buttons["Download details"].tap()
    let progress = app.descendants(matching: .any)["download-progress"].firstMatch
    let complete = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Downloads complete"), object: progress)
    XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 60), .completed)
    app.tabBars.buttons["Stories"].tap()
    headline.firstMatch.tap()
    XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
    XCTAssertTrue(
      app.webViews.staticTexts["Offline reading works even when the connection disappears."]
        .waitForExistence(timeout: 15))
    if app.buttons["Unsave"].exists { app.buttons["Unsave"].tap() }
    app.buttons["Save"].tap()
    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:9", "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(headline.waitForExistence(timeout: 15))
    headline.firstMatch.tap()
    XCTAssertTrue(
      app.webViews.staticTexts["Offline reading works even when the connection disappears."]
        .waitForExistence(timeout: 15))
    app.buttons["Comments"].tap()
    XCTAssertTrue(app.staticTexts["A thoughtful offline reply."].waitForExistence(timeout: 15))
  }

  @MainActor func testInterruptedArticleHandoffRecoversOnRelaunch() async throws {
    let base = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    let server = base + "/background-edition/" + UUID().uuidString
    let endpoint = try XCTUnwrap(URL(string: server + "/test"))
    var publish = URLRequest(url: endpoint)
    publish.httpMethod = "POST"
    publish.httpBody = try JSONEncoder().encode(["publish": true])
    _ = try await URLSession.shared.data(for: publish)

    let app = XCUIApplication()
    app.launchEnvironment["TAB1_TEST_DIAGNOSTICS_SUITE"] = "tab1.test." + UUID().uuidString
    let args = ["--ui-testing", "-server", server, "-automatic", "YES", "-showReadStories", "YES"]
    func openLog() {
      let archive = app.tabBars.buttons["Stories"]
      archive.tap()
      let details = app.buttons["Download details"]
      if !details.waitForExistence(timeout: 2) { archive.tap() }
      details.tap()
      let log = app.buttons["Background download log"]
      if !log.isHittable { app.swipeUp() }
      log.tap()
    }
    app.launchArguments = args + ["--reset-ui-library", "--hold-staged-article"]
    app.launch()
    XCTAssertTrue(app.staticTexts["Afternoon edition"].firstMatch.waitForExistence(timeout: 20))
    openLog()
    XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Test article staged for relaunch")).firstMatch.waitForExistence(timeout: 5))
    app.terminate()

    app.launchArguments = args
    app.launch()
    let headline = app.staticTexts["Afternoon edition"].firstMatch
    XCTAssertTrue(headline.waitForExistence(timeout: 15))
    headline.tap()
    XCTAssertTrue(app.webViews.staticTexts["The afternoon report is ready to read offline."].waitForExistence(timeout: 10))
    openLog()
    XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Article handoff recovery: recovered=1")).firstMatch.waitForExistence(timeout: 5))
    let (data, _) = try await URLSession.shared.data(from: endpoint)
    let state = try JSONDecoder().decode([String: Bool].self, from: data)
    XCTAssertEqual(state["served"], true)
    XCTAssertEqual(state["duplicateArticleRequest"], false)

    app.terminate()
    publish.httpBody = try JSONEncoder().encode(["disconnect": true])
    _ = try await URLSession.shared.data(for: publish)
    app.launchEnvironment["TAB1_TEST_DIAGNOSTICS_SUITE"] = "tab1.test." + UUID().uuidString
    app.launch()
    XCTAssertTrue(headline.waitForExistence(timeout: 15))
    headline.tap()
    XCTAssertTrue(app.webViews.staticTexts["The afternoon report is ready to read offline."].waitForExistence(timeout: 10))
    openLog()
    XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@",
      "Article handoff recovery: recovered=0, already saved=0, discarded=0, uncommitted=0, unreadable=0")).firstMatch.waitForExistence(timeout: 5))
  }

  @MainActor func testUnchangedBackgroundEditionReportsNoData() async throws {
    let base = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    let server = base + "/background-edition/" + UUID().uuidString
    let endpoint = try XCTUnwrap(URL(string: server + "/test"))
    var publish = URLRequest(url: endpoint)
    publish.httpMethod = "POST"
    publish.httpBody = try JSONEncoder().encode(["publish": true])
    _ = try await URLSession.shared.data(for: publish)
    let app = XCUIApplication()
    app.launchEnvironment["TAB1_TEST_DIAGNOSTICS_SUITE"] = "tab1.test." + UUID().uuidString
    app.launchArguments = ["--ui-testing", "--reset-ui-library", "-server", server, "-automatic", "YES"]
    app.launch()
    XCTAssertTrue(app.staticTexts["Afternoon edition"].firstMatch.waitForExistence(timeout: 20))
    // The foreground image request follows installation of the article body.
    var ready = false
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while !ready && ContinuousClock.now < deadline {
      let (data, _) = try await URLSession.shared.data(from: endpoint)
      ready = try JSONDecoder().decode([String: Bool].self, from: data)["imageRequested"] == true
      if !ready { try await Task.sleep(for: .milliseconds(250)) }
    }
    XCTAssertTrue(ready)
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
    try await Task.sleep(for: .seconds(2))
    app.activate()
    XCTAssertTrue(app.staticTexts["Afternoon edition"].firstMatch.waitForExistence(timeout: 10))
    let archive = app.tabBars.buttons["Stories"]
    archive.tap()
    let details = app.buttons["Download details"]
    if !details.waitForExistence(timeout: 2) { archive.tap() }
    XCTAssertTrue(details.waitForExistence(timeout: 5))
    details.tap()
    let log = app.buttons["Background download log"]
    if !log.isHittable { app.swipeUp() }
    log.tap()
    XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@",
      "cards changed=false, new stories=0, changed story files=0, result=noData")).firstMatch.waitForExistence(timeout: 10))
  }

  @MainActor func testNewEditionDownloadsWhileBackgrounded() async throws {
    try await checkBackgroundEdition(refreshInProgress: false)
  }

  @MainActor func testInProgressRefreshDownloadsWhileBackgrounded() async throws {
    try await checkBackgroundEdition(refreshInProgress: true)
  }

  @MainActor func testBackgroundEditionRetriesBadGateway() async throws {
    try await checkBackgroundEdition(refreshInProgress: false, failFirstArticle: true)
  }

  @MainActor func testCachedEditionDownloadsInBackgroundWhenSyncFails() async throws {
    try await checkBackgroundEdition(refreshInProgress: false, cachedBeforeExit: true)
  }

  @MainActor private func checkBackgroundEdition(
    refreshInProgress: Bool, failFirstArticle: Bool = false, cachedBeforeExit: Bool = false
  ) async throws {
    let fixtureServer = ProcessInfo.processInfo.environment["TAB1_FIXTURE_SERVER"] ?? "http://localhost:3068"
    let server = fixtureServer + "/background-edition/" + UUID().uuidString
    func fixture(_ action: String? = nil, flag: String = "served") async throws -> Bool {
      var request = URLRequest(url: URL(string: server + "/test")!)
      if let action {
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode([action: true])
      }
      let (data, response) = try await URLSession.shared.data(for: request)
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
      return try JSONDecoder().decode([String: Bool].self, from: data)[flag] == true
    }

    let app = XCUIApplication()
    app.launchEnvironment["TAB1_TEST_DIAGNOSTICS_SUITE"] = "tab1.test." + UUID().uuidString
    if refreshInProgress { _ = try await fixture("holdFirst") }
    if failFirstArticle { _ = try await fixture("failFirstArticle") }
    if cachedBeforeExit { _ = try await fixture("publish") }
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "--reset-ui-library", "-server", server, "-automatic", cachedBeforeExit ? "NO" : "YES"]
    app.launch()
    let status = refreshInProgress ? "Updating stories…" : "cards-updated"
    XCTAssertTrue(app.staticTexts[status].waitForExistence(timeout: 30))
    if cachedBeforeExit {
      XCTAssertTrue(app.staticTexts["Afternoon edition"].exists)
      app.terminate()
      _ = try await fixture("failSync")
      app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", server, "-automatic", "YES"]
      app.launch()
      XCTAssertTrue(app.staticTexts["Couldn’t update stories. Retrying automatically…"].waitForExistence(timeout: 15))
      let servedBeforeExit = try await fixture()
      XCTAssertFalse(servedBeforeExit)
    } else {
      XCTAssertFalse(app.staticTexts["Afternoon edition"].exists)
    }
    XCUIDevice.shared.press(.home)
    XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8) || app.state == .runningBackgroundSuspended)
    _ = try await fixture("publish")
    let deadline = ContinuousClock.now.advanced(by: .seconds(40))
    var served = try await fixture()
    while !served && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(250))
      served = try await fixture()
    }
    XCTAssertTrue(served, "The new article must be fetched before foregrounding")
    let imageBeforeOpen = try await fixture(flag: "imageRequested")
    XCTAssertFalse(imageBeforeOpen, "Images should wait until foreground activation")
    _ = try await fixture("disconnect")
    app.activate()
    let headline = app.staticTexts["Afternoon edition"].firstMatch
    XCTAssertTrue(headline.waitForExistence(timeout: 10))
    headline.tap()
    let body = app.webViews.staticTexts["The afternoon report is ready to read offline."]
    XCTAssertTrue(body.waitForExistence(timeout: 15))
    let imageDeadline = ContinuousClock.now.advanced(by: .seconds(15))
    var imageAfterOpen = try await fixture(flag: "imageRequested")
    while !imageAfterOpen && ContinuousClock.now < imageDeadline {
      try await Task.sleep(for: .milliseconds(250))
      imageAfterOpen = try await fixture(flag: "imageRequested")
    }
    XCTAssertTrue(imageAfterOpen, "Deferred article images must resume on reopening")

    app.terminate()
    app.launchArguments = ["--ui-testing", "-showReadStories", "YES", "-server", "http://localhost:9", "-automatic", "NO"]
    app.launch()
    XCTAssertTrue(headline.waitForExistence(timeout: 10))
    headline.tap()
    XCTAssertTrue(body.waitForExistence(timeout: 10))
    if failFirstArticle {
      app.tabBars.buttons["Stories"].tap()
      app.buttons["Download details"].tap()
      let log = app.buttons["Background download log"]
      if !log.isHittable { app.swipeUp() }
      log.tap()
      let report = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "last 48 hourly periods")).firstMatch
      XCTAssertTrue(report.waitForExistence(timeout: 5))
      for evidence in ["Entered background", "newly discovered stories", "article · HTTP 502",
                       "article · retry submitted", "article · completed", "System queue (background check ended)",
                       "System queue (activation)", "article attempt 1 timing sample: queued=",
                       "article attempt 2 timing sample: queued=", "article · attempt 1 network timing:",
                       "article · attempt 2 network timing:", "request=", "last byte=", "article retry causes:", "result=newData"] {
        XCTAssertTrue(report.label.contains(evidence), "Missing diagnostic: \(evidence)")
      }
      XCTAssertFalse(report.label.contains("example.org"))
      XCTAssertTrue(app.buttons["Share log"].exists)
    }
  }
}
