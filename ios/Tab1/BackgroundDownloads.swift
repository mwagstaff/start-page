import Foundation
import UIKit

// The receipt is written first. Renaming the URLSession file to "body" commits
// the handoff before the delegate returns, without copying the article bytes.
private struct ArticleReceipt: Codable {
  let descriptor: DownloadDescriptor
  let task: Int
  let received: Date

  static let root = URL.applicationSupportDirectory.appending(path:
    ProcessInfo.processInfo.arguments.contains("--ui-testing") ? "ArticleInboxTests" : "ArticleInbox",
    directoryHint: .isDirectory)

  static func directory(for item: DownloadDescriptor) -> URL {
    root.appending(path: fileID((item.scope ?? "") + "|" + item.story), directoryHint: .isDirectory)
  }

  @concurrent static func hasBody(in directory: URL) async -> Bool {
    FileManager.default.fileExists(atPath: directory.appending(path: "body").path)
  }

  @concurrent static func read(from directory: URL) async throws -> Self {
    try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appending(path: "receipt.json")))
  }

  var directory: URL { Self.directory(for: descriptor) }
  var body: URL { directory.appending(path: "body") }
  var trace: ArticleHandoff {
    ArticleHandoff(key: ArticleHandoff.key(descriptor, task: task), at: received, directory: directory)
  }

  func stage(_ source: URL) throws -> Bool {
    let files = FileManager.default
    if files.fileExists(atPath: body.path) { return false }
    try files.createDirectory(at: directory, withIntermediateDirectories: true,
                              attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    var root = Self.root
    var attributes = URLResourceValues()
    attributes.isExcludedFromBackup = true
    try root.setResourceValues(attributes)
    try JSONEncoder().encode(self).write(to: directory.appending(path: "receipt.json"), options: .atomic)
    try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: source.path)
    try files.moveItem(at: source, to: body)
    return true
  }
}

final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  static let shared = BackgroundDownloads()
  var completion: (() -> Void)?
  @MainActor private var activeKeys: Set<String> = []
  // URLSession delivers delegate events on its serial delegate queue.
  private var pending: Task<Void, Never>?
  private func handle(_ operation: @escaping @MainActor () async -> Void) {
    let previous = pending
    pending = Task {
      await previous?.value
      await operation()
    }
  }
  // Inventory interrupted handoffs before connecting the delegate. Either operation
  // can take time after suspension, especially with a large system transfer queue.
  private static let connection = Task.detached(priority: .utility) {
    let handoffs = Result { try previousHandoffs() }

    let identifier = ProcessInfo.processInfo.arguments.contains("--ui-testing")
      ? "tab1.dev.skynolimit.downloads.tests" : "tab1.dev.skynolimit.downloads"
    let config = URLSessionConfiguration.background(withIdentifier: identifier)
    config.sessionSendsLaunchEvents = true
    config.allowsCellularAccess = true
    config.isDiscretionary = false
    config.httpMaximumConnectionsPerHost = 3
    // Keep the system resource timeout so a suspended or offline transfer can resume later.
    let session = URLSession(configuration: config, delegate: BackgroundDownloads.shared, delegateQueue: nil)
    return (session: session, handoffs: handoffs)
  }
  private var session: URLSession { get async { await Self.connection.value.session } }
  @concurrent func cancelAccountTasks(previousScope: String?) async {
    let session = await session
    for task in await session.allTasks { task.cancel() }
    await MainActor.run { activeKeys.removeAll() }
    await withCheckedContinuation { continuation in
      session.delegateQueue.addOperation {
        let files = FileManager.default
        let folders = (try? files.contentsOfDirectory(at: ArticleReceipt.root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders {
          if let data = try? Data(contentsOf: folder.appending(path: "receipt.json")),
             let item = try? JSONDecoder().decode(ArticleReceipt.self, from: data),
             item.descriptor.scope == previousScope {
            try? files.removeItem(at: folder)
          }
        }
        continuation.resume()
      }
    }
  }
  // Capture the old process's receipts before reconnecting the delegate.
  // New callbacks in this process own their own staged files.
  private static func previousHandoffs() throws -> [URL] {
    let files = FileManager.default
    do {
      return try files.contentsOfDirectory(at: ArticleReceipt.root, includingPropertiesForKeys: nil).filter { folder in
        let names = try files.contentsOfDirectory(atPath: folder.path)
        if names.contains("body") { return true }
        // No delegate is connected yet. This stage stopped before the file move.
        try files.removeItem(at: folder)
        return false
      }
    } catch CocoaError.fileReadNoSuchFile { return [] }
  }
  func reconnect() { _ = Self.connection }

  @concurrent private func removeHandoff(_ directory: URL) async throws {
    try FileManager.default.removeItem(at: directory)
  }

  @MainActor func recoverArticles(in store: LibraryStore) async {
    var recovered: [ArticleHandoff] = []
    var alreadySaved = 0, discarded = 0, unreadable = 0
    do {
      for directory in try await Self.connection.value.handoffs.get() {
        do {
          let item = try await ArticleReceipt.read(from: directory)
          guard item.directory.lastPathComponent == directory.lastPathComponent,
                item.descriptor.scope == store.downloadScope else {
            try await removeHandoff(directory)
            discarded += 1
            continue
          }
          if let article = store.library.entries[item.descriptor.story]?.article, !article.needsImageUpgrade {
            try await removeHandoff(directory)
            alreadySaved += 1
            continue
          }
          let trace = item.trace
          ArticleTimingLog.shared.append("Article recovery processing began " + trace.key, at: .now)
          await store.installRecoveredArticle(item.descriptor, from: item.body, handoff: trace)
          if await ArticleReceipt.hasBody(in: directory) || trace.confirmed {
            recovered.append(trace)
          } else { discarded += 1 }
        } catch is DecodingError {
          // Without a valid descriptor this file cannot be matched to a story.
          try? await removeHandoff(directory)
          discarded += 1
        } catch {
          unreadable += 1
        }
      }
    } catch { unreadable += 1 }
    if !recovered.isEmpty { store.persist(); await store.flushPersistence() }
    let saved = recovered.count { $0.confirmed }
    DownloadDiagnostics.shared.event("Article handoff recovery: recovered=\(saved), already saved=\(alreadySaved), discarded=\(discarded), uncommitted=\(recovered.count - saved), unreadable=\(unreadable)", retaining: .discovery)
  }
  // Register surviving system tasks before creating new ones, once per process.
  @MainActor private lazy var restoration = Task { @MainActor in
    await restoreSessionTasks()
  }
  @MainActor func restoreActivity() async { await restoration.value }
  @MainActor private func restoreSessionTasks() async {
    let tasks = await describedTasks()
    for (index, pair) in tasks.enumerated() {
      if index.isMultiple(of: 32) { await Task.yield() }
      let (task, descriptor) = pair
      guard task.state != .completed && task.state != .canceling else { continue }
      guard descriptor.scope == LibraryStore.shared.downloadScope else { task.cancel(); continue }
      activeKeys.insert(descriptor.key)
      LibraryStore.shared.trackDownload(descriptor)
    }
    DownloadDiagnostics.shared.event("Restored \(activeKeys.count) system transfers")
  }
  @concurrent private func describedTasks() async -> [(URLSessionTask, DownloadDescriptor)] {
    await session.allTasks.compactMap { task in
      guard let item = descriptor(for: task) else { return nil }
      return (task, item)
    }
  }
  @concurrent func logQueue(_ occasion: String) async {
    let scope = await LibraryStore.shared.downloadScope
    let tasks = await describedTasks()
    var first = 0, retries = 0, deferred = 0, images = 0, comments = 0
    let now = Date.now
    var next: Date?
    var oldestFirst: Date?
    var reasons: [String: Int] = [:]
    for (task, item) in tasks where task.state != .completed && task.state != .canceling && item.scope == scope {
      switch item.kind {
      case "article":
        if (item.retryAttempt ?? 0) > 0 {
          retries += 1
          let reason = item.retryHTTPStatus.map { "HTTP \($0)" }
            ?? item.retryTransportCode.map { "transport \($0)" } ?? "unknown"
          reasons[reason, default: 0] += 1
          if let date = task.earliestBeginDate, date > now {
            deferred += 1
            next = min(next ?? date, date)
          }
        } else {
          first += 1
          if let date = item.queuedAt { oldestFirst = min(oldestFirst ?? date, date) }
        }
      case "comments": comments += 1
      case "image": images += 1
      default: break
      }
    }
    let causes = reasons.keys.sorted().map { "\($0)=\(reasons[$0] ?? 0)" }.joined(separator: ", ")
    await DownloadDiagnostics.shared.event("System queue (\(occasion)): articles first attempt=\(first) (oldest known submission=\(oldestFirst?.ISO8601Format() ?? "unknown")), retry=\(retries) (future earliest start=\(deferred), next=\(next?.ISO8601Format() ?? "none")), images=\(images), comments=\(comments), article retry causes: \(causes.isEmpty ? "none" : causes)")
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    guard let item = descriptor(for: task) else { return }
    let start = metrics.transactionMetrics.first?.requestStartDate
    let end = metrics.transactionMetrics.last?.responseEndDate
    let callback = Date.now
    if item.kind == "article", let end {
      ArticleTimingLog.shared.append("Article last byte " + ArticleHandoff.key(item, task: task.taskIdentifier), at: end)
    }
    handle {
      guard item.scope == LibraryStore.shared.downloadScope else { return }
      DownloadDiagnostics.shared.networkTiming(kind: item.kind, attempt: (item.retryAttempt ?? 0) + 1,
                                              queued: item.queuedAt, start: start, end: end, callback: callback)
    }
  }

  private func descriptor(for task: URLSessionTask) -> DownloadDescriptor? {
    guard let text = task.taskDescription, let data = text.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(DownloadDescriptor.self, from: data)
  }
  @MainActor func enqueue(url: URL, token: String?, descriptor: DownloadDescriptor, earliest: Date? = nil) async {
    let scope = LibraryStore.shared.downloadScope
    await LibraryStore.shared.load()
    await restoreActivity()
    guard scope == LibraryStore.shared.downloadScope, !LibraryStore.shared.switchingLibrary else { return }
    var descriptor = descriptor
    descriptor.scope = LibraryStore.shared.downloadScope
    guard !activeKeys.contains(descriptor.key) else { return }
    if descriptor.kind == "article" {
      let directory = ArticleReceipt.directory(for: descriptor)
      let staged = await ArticleReceipt.hasBody(in: directory)
      guard !staged, scope == LibraryStore.shared.downloadScope, !LibraryStore.shared.switchingLibrary else { return }
      if let article = LibraryStore.shared.library.entries[descriptor.story]?.article, !article.needsImageUpgrade { return }
    }
    guard activeKeys.insert(descriptor.key).inserted else { return }
    var request = URLRequest(url: url)
    request.timeoutInterval = descriptor.kind == "comments" ? 90 : 45
    if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    if earliest != nil { descriptor.retryAttempt = 1 }
    await start(request, descriptor: descriptor, delay: earliest.map { max(0, $0.timeIntervalSinceNow) })
  }
  @MainActor private func start(
    _ request: URLRequest, descriptor: DownloadDescriptor, delay: TimeInterval? = nil
  ) async {
    var descriptor = descriptor
    descriptor.queuedAt = .now
    activeKeys.insert(descriptor.key)
    LibraryStore.shared.trackDownload(descriptor)
    await submit(request, descriptor: descriptor, delay: delay)
    if descriptor.kind == "article", (descriptor.retryAttempt ?? 0) == 0 {
      DownloadDiagnostics.shared.transfer("article attempt 1 submitted", descriptor.articleOrigin ?? "origin unavailable")
    }
    DownloadDiagnostics.shared.transfer(descriptor.kind, delay == nil ? "submitted" : "retry submitted")
  }
  @concurrent private func submit(
    _ request: URLRequest, descriptor: DownloadDescriptor, delay: TimeInterval?
  ) async {
    let task = await session.downloadTask(with: request)
    if descriptor.kind == "article" && (descriptor.retryAttempt ?? 0) == 0 && descriptor.articleOrigin != "previous article failure" && descriptor.articleOrigin != "extraction upgrade" {
      task.priority = URLSessionTask.highPriority
    } else if ["image", "backdrop"].contains(descriptor.kind) {
      task.priority = URLSessionTask.lowPriority
    }
    task.taskDescription = String(
      data: (try? JSONEncoder().encode(descriptor)) ?? Data(), encoding: .utf8)
    if let delay { task.earliestBeginDate = Date(timeIntervalSinceNow: delay) }
    let (scope, state) = await MainActor.run { (LibraryStore.shared.downloadScope, UIApplication.shared.applicationState) }
    guard descriptor.scope == scope else { task.cancel(); return }
    if ["image", "backdrop"].contains(descriptor.kind), state == .background { return }
    task.resume()
  }

  @concurrent func resumeForegroundImageTransfers() async {
    for task in await session.allTasks where task.state == .suspended {
      guard let item = descriptor(for: task), ["image", "backdrop"].contains(item.kind) else { continue }
      guard !Task.isCancelled, await UIApplication.shared.applicationState != .background else { return }
      guard item.scope == (await LibraryStore.shared.downloadScope) else { continue }
      task.resume()
    }
  }
  @MainActor private func finish(_ descriptor: DownloadDescriptor, failed: Bool) {
    guard descriptor.scope == LibraryStore.shared.downloadScope else { return }
    if descriptor.kind != "backdrop" {
      DownloadDiagnostics.shared.transfer(descriptor.kind, failed ? "failed" : "completed")
    }
    activeKeys.remove(descriptor.key)
    LibraryStore.shared.finishDownload(descriptor, failed: failed)
  }
  @MainActor private func fail(
    _ descriptor: DownloadDescriptor, request: URLRequest?,
    message: String, delay: TimeInterval?, cooldown: TimeInterval = 3600,
    httpStatus: Int? = nil, transportCode: Int? = nil, terminal: Bool = false
  ) async {
    guard descriptor.scope == LibraryStore.shared.downloadScope else { return }
    if let delay, let request {
      var next = descriptor
      next.retryHTTPStatus = httpStatus
      next.retryTransportCode = transportCode
      next.retryAttempt = (descriptor.retryAttempt ?? 0) + 1
      await start(request, descriptor: next, delay: delay)
    } else {
      LibraryStore.shared.downloadFailed(descriptor, error: message, cooldown: cooldown, terminal: terminal)
      finish(descriptor, failed: true)
    }
  }
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard let descriptor = descriptor(for: downloadTask) else { return }
    let response = downloadTask.response as? HTTPURLResponse
    let status = response?.statusCode ?? 0
    let receipt = descriptor.kind == "article" && status == 200
      ? ArticleReceipt(descriptor: descriptor, task: downloadTask.taskIdentifier, received: .now) : nil
    let handoff = receipt?.trace ?? (descriptor.kind == "article" ? ArticleHandoff(key: ArticleHandoff.key(descriptor, task: downloadTask.taskIdentifier), at: .now) : nil)
    if let handoff {
      ArticleTimingLog.shared.append("Article file handed to Tab1 " + handoff.key + " HTTP=\(status)", at: handoff.at)
    }
    let request = downloadTask.originalRequest
    let copy = receipt?.body ?? URL.temporaryDirectory.appending(path: UUID().uuidString)
    do {
      if let receipt {
        guard try receipt.stage(location) else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing"),
           ProcessInfo.processInfo.arguments.contains("--hold-staged-article") {
          handle { DownloadDiagnostics.shared.event("Test article staged for relaunch") }
          return
        }
        #endif
      } else { try FileManager.default.moveItem(at: location, to: copy) }
    } catch {
      handle {
        await LibraryStore.shared.load()
        await self.fail(
          descriptor, request: nil,
          message: "Could not save the download: \(error.localizedDescription)", delay: nil)
      }
      return
    }
    handle {
      if let handoff { ArticleTimingLog.shared.append("Article processing began " + handoff.key, at: .now) }
      await LibraryStore.shared.load()
      guard descriptor.scope == LibraryStore.shared.downloadScope else { try? FileManager.default.removeItem(at: receipt?.directory ?? copy); return }
      if status != 200 {
        let payload = await Task.detached(priority: .utility) {
          defer { try? FileManager.default.removeItem(at: copy) }
          return (try? Data(contentsOf: copy)).flatMap {
            try? JSONDecoder().decode(DownloadServerError.self, from: $0)
          }
        }.value
        DownloadDiagnostics.shared.transfer(descriptor.kind, "HTTP \(status)")
        if status == 413 && payload?.error == "The response is too large to save." {
          DownloadDiagnostics.shared.transfer(descriptor.kind, "publisher response exceeded server byte limit")
        }
        let delay = DownloadRetry.delay(
          attempt: descriptor.retryAttempt ?? 0, status: status,
          retryable: payload?.retryable,
          retryAfter: response?.value(forHTTPHeaderField: "Retry-After"))
        let message = payload?.error ?? "Download failed (HTTP \(status))."
        await self.fail(descriptor, request: request, message: message, delay: delay,
                  cooldown: [403, 404, 410, 422].contains(status) ? 86400 : 3600, httpStatus: status,
                  terminal: payload?.retryable == false || (payload?.retryable == nil && [403, 404, 410, 413, 422].contains(status)))
      } else {
        await LibraryStore.shared.receiveDownload(
          descriptor, file: copy, status: status, mime: response?.mimeType, handoff: handoff)
        let entry = LibraryStore.shared.library.entries[descriptor.story]
        self.finish(descriptor, failed: entry == nil || entry?.failures?[descriptor.failureKey] != nil)
      }
    }
  }

  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
  ) { if totalBytesWritten > 20_000_000 { downloadTask.cancel() } }
  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let error, let descriptor = descriptor(for: task) else { return }
    let request = task.originalRequest
    handle {
      await LibraryStore.shared.load()
      guard descriptor.scope == LibraryStore.shared.downloadScope else { return }
      DownloadDiagnostics.shared.transfer(descriptor.kind, "transport error \((error as NSError).code)")
      let delay = DownloadRetry.delay(
        attempt: descriptor.retryAttempt ?? 0, error: error as NSError)
      // A background URLSession already waits for connectivity. Queue an eligible
      // retry immediately while offline, and let iOS start it when a route returns.
      let offline = !LibraryStore.shared.online && (descriptor.retryAttempt ?? 0) == 0
      let temporary = DownloadRetry.isTemporaryConnectionError(error as NSError)
      await self.fail(descriptor, request: request, message: error.localizedDescription,
                delay: offline ? delay.map { _ in 0 } : delay,
                cooldown: temporary ? 0 : 3600, transportCode: (error as NSError).code)
    }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    let writes = pending
    pending = nil
    Task {
      await writes?.value
      await LibraryStore.shared.flushPersistence()
      await DownloadDiagnostics.shared.flush()
      await MainActor.run {
        self.completion?()
        self.completion = nil
      }
    }
  }
}
final class AppDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
  ) -> Bool {
    DownloadDiagnostics.shared.conditions("Process launched")
    BackgroundRefresh.register()
    if !ProcessInfo.processInfo.arguments.contains("--ui-testing") { application.registerForRemoteNotifications() }
    return true
  }

  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
    StoryPush.shared.registered(token)
  }
  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    DownloadDiagnostics.shared.event("APNs registration failed: \((error as NSError).domain) \((error as NSError).code)")
  }
  func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                   fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    StoryPush.shared.received(userInfo, completion: completionHandler)
  }

  @MainActor static func refreshOnBackgroundEntry() {
    let application = UIApplication.shared
    let store = LibraryStore.shared
    DownloadDiagnostics.shared.conditions("Entered background, automatic=\(store.automatic), online=\(store.online), pending articles=\(store.pendingStoryDownloads)")
    let next = BackgroundRefresh.schedule(online: store.online)
    var identifier: UIBackgroundTaskIdentifier = .invalid
    var work: Task<Void, Never>?
    func finish() {
      guard identifier != .invalid else { return }
      application.endBackgroundTask(identifier)
      identifier = .invalid
    }
    identifier = application.beginBackgroundTask(withName: "Update offline stories") {
      DownloadDiagnostics.shared.event("Background entry time expired")
      work?.cancel()
      finish()
    }
    store.persist()
    work = Task {
      if identifier != .invalid {
        let success = await store.refreshInBackground(leavingApp: true)
        DownloadDiagnostics.shared.event("Background entry check finished: result=\(success.diagnosticName)")
      } else {
        DownloadDiagnostics.shared.event("No execution time for background entry check")
      }
      await store.flushPersistence()
      await next.value
      finish()
    }
  }
  func application(
    _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    DownloadDiagnostics.shared.event("iOS delivered background URLSession events")
    BackgroundDownloads.shared.completion = completionHandler
    BackgroundDownloads.shared.reconnect()
  }
}
