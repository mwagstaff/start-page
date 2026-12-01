import AuthenticationServices
import BackgroundTasks
import Foundation
import Network
import OSLog
import Observation
import Security

let homeLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "tab1", category: "Home")

// Observe each collection independently so receiving an article doesn't rebuild the card list.
@MainActor @Observable final class LiveLibrary {
  var cards: [Card] = []
  var entries: [String: Entry] = [:]
  struct FeedItem: Equatable {
    let date: Date
    let group: FeedGroup
    init(_ entry: Entry) {
      date = entry.story.published ?? entry.collected
      group = entry.feedGroup ?? FeedGroup(source: entry.story)
    }
  }
  // Article and image transfers don't invalidate the lightweight feed index.
  private(set) var feedItems: [String: FeedItem] = [:]
  private(set) var hiddenThisVisit: Set<String> = []
  private(set) var excludedFromLatest: Set<String> = []

  func beginFeedVisit(latest: Bool) {
    hiddenThisVisit = Set(reading.compactMap { $0.value.read ? $0.key : nil })
    // Keep Latest's allocation while the reader browses its overflow.
    if latest { excludedFromLatest = hiddenThisVisit }
  }
  func showUnread(_ id: String) {
    hiddenThisVisit.remove(id)
  }
  func reconcileUnread() {
    let stillHidden = hiddenThisVisit.filter { reading[$0]?.read == true }
    if stillHidden != hiddenThisVisit { hiddenThisVisit = stillHidden }
  }
  func collect(_ story: Story, group: FeedGroup? = nil) {
    var entry = entries[story.id] ?? Entry(story: story)
    entry.story = story
    if let group { entry.feedGroup = group }
    entries[story.id] = entry
    let item = FeedItem(entry)
    if feedItems[story.id] != item { feedItems[story.id] = item }
  }
  func removeEntry(_ id: String) {
    entries.removeValue(forKey: id)
    feedItems.removeValue(forKey: id)
  }
  var settings: JSONValue = .object([:])
  var baseline: JSONValue = .object([:])
  var catalogue: JSONValue = .object([:])
  var weather: JSONValue = .null
  var backdrop: JSONValue?
  var backdropFile: String?
  var reading: [String: Reading] = [:]
  var pending: [String: ReadingPatch] = [:]
  var revision = 0
  var updated: Date?
  var lastArticleDownload: Date?
  init(_ value: Library = Library()) {
    cards = value.cards
    entries = value.entries
    for card in cards {
      for story in card.items where entries[story.id]?.feedGroup == nil {
        entries[story.id]?.feedGroup = FeedGroup(card: card)
      }
    }
    feedItems = entries.mapValues(FeedItem.init)
    settings = value.settings
    baseline = value.baseline
    catalogue = value.catalogue
    weather = value.weather
    backdrop = value.backdrop
    backdropFile = value.backdropFile
    reading = value.reading
    pending = value.pending
    revision = value.revision
    updated = value.updated
    lastArticleDownload = value.lastArticleDownload
    beginFeedVisit(latest: true)
  }
  var snapshot: Library {
    Library(cards: cards, entries: entries, settings: settings, baseline: baseline,
            catalogue: catalogue, weather: weather, backdrop: backdrop, backdropFile: backdropFile,
            reading: reading, pending: pending, revision: revision, updated: updated,
            lastArticleDownload: lastArticleDownload)
  }
}

@MainActor @Observable final class LibraryStore {
  static let shared = LibraryStore()
  private(set) var library = LiveLibrary()
  var appTopics: Set<String> = []
  private(set) var backdropGeneration = 0
  var busy: Bool { currentRefresh != nil }
  var message = "Ready for your next journey"
  var lastError: String?
  var downloadActivity: [String: DownloadActivity] = [:]
  private struct StoryTransfers {
    var active = 0
    var retrying = 0
  }
  private var transfersByStory: [String: StoryTransfers] = [:]
  private var schedulingDepth = 0
  private(set) var savedFirstAttemptArticles = 0
  private(set) var finishedFiles = 0
  private(set) var failedFiles = 0
  var hasActiveDownloads: Bool { schedulingDepth > 0 || !downloadActivity.isEmpty }
  var showsDownloadProgress: Bool {
    online && downloadActivity.values.contains { !$0.retrying }
  }
  var queuedRetryCount: Int { downloadActivity.values.count(where: \.retrying) }
  var totalFiles: Int { finishedFiles + failedFiles + downloadActivity.count }

  private func resetDownloadCountsIfIdle() {
    if !hasActiveDownloads {
      finishedFiles = 0
      failedFiles = 0
    }
  }
  private func beginScheduling() {
    resetDownloadCountsIfIdle()
    schedulingDepth += 1
  }
  func trackDownload(_ descriptor: DownloadDescriptor) {
    guard descriptor.kind != "backdrop" else { return }
    resetDownloadCountsIfIdle()
    let retrying = (descriptor.retryAttempt ?? 0) > 0
    let previous = downloadActivity[descriptor.key]
    guard previous?.retrying != retrying else { return }
    if descriptor.kind == "article", !retrying, savedFirstAttemptArticles > 0,
       firstAttemptStoryDownloads == 0 {
      savedFirstAttemptArticles = 0
    }
    downloadActivity[descriptor.key] = DownloadActivity(
      story: descriptor.story, kind: descriptor.kind, retrying: retrying)
    var counts = transfersByStory[descriptor.story] ?? StoryTransfers()
    if previous == nil { counts.active += 1 }
    if previous?.retrying == true { counts.retrying -= 1 }
    if retrying { counts.retrying += 1 }
    transfersByStory[descriptor.story] = counts
  }
  func finishDownload(_ descriptor: DownloadDescriptor, failed: Bool) {
    guard let previous = downloadActivity.removeValue(forKey: descriptor.key),
          var counts = transfersByStory[descriptor.story] else { return }
    counts.active -= 1
    if previous.retrying { counts.retrying -= 1 }
    transfersByStory[descriptor.story] = counts.active > 0 ? counts : nil
    if failed { failedFiles += 1 } else { finishedFiles += 1 }
    if downloadActivity.isEmpty {
      if pendingDownloadSave != nil { persist() }
      Task {
        await persistence.flush()
        usedBytes = await disk.usage(root)
      }
    }
  }
  private(set) var online = true
  private(set) var showOfflineBanner = false
  private var offlineNotice: Task<Void, Never>?
  private var retryTask: Task<Void, Never>?
  var hasScheduledRetry: Bool { retryTask != nil }
  private var retryDelay = 5
  private(set) var needsRefreshRetry = UserDefaults.standard.bool(forKey: "needsRefreshRetry") {
    didSet { UserDefaults.standard.set(needsRefreshRetry, forKey: "needsRefreshRetry") }
  }

  private func connectivityChanged(connected: Bool) {
    guard online != connected else { return }
    DownloadDiagnostics.shared.event("Network path connected=\(connected)")
    online = connected
    offlineNotice?.cancel()
    retryTask?.cancel()
    if connected {
      showOfflineBanner = false
      retryDelay = 5
      if busy { refreshAfterCurrent = true } else { requestHomeRefresh() }
    } else {
      needsRefreshRetry = true
      BackgroundRefresh.schedule(online: online)
      offlineNotice = Task {
        do { try await Task.sleep(for: .seconds(30)) } catch { return }
        showOfflineBanner = true
      }
    }
  }

  private func retryRefreshLater() {
    needsRefreshRetry = true
    guard online else { return } // The path monitor starts the retry on reconnection.
    let delay = retryDelay
    retryDelay = min(delay * 2, 60)
    retryTask = Task {
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      retryTask = nil
      await refresh(download: automatic)
    }
  }
  var server: String { didSet { UserDefaults.standard.set(server, forKey: "server") } }
  var budgetGB: Double { didSet { UserDefaults.standard.set(budgetGB, forKey: "budgetGB") } }
  var automatic = true {
    didSet {
      UserDefaults.standard.set(automatic, forKey: "automatic")
      pushPreferencesChanged()
      BackgroundRefresh.schedule(online: online)
    }
  }
  private(set) var signInProvider = UserDefaults.standard.string(forKey: "tab1.signInProvider")
  func setSignInProvider(_ value: String?) {
    signInProvider = ["google", "apple"].contains(value ?? "") ? value : nil
    UserDefaults.standard.set(signInProvider, forKey: "tab1.signInProvider")
  }
  private(set) var accountActive = UserDefaults.standard.bool(forKey: "tab1.accountActive")
  private static let scopeKey = ProcessInfo.processInfo.arguments.contains("--ui-testing")
    ? "tab1.test.downloadScope" : "tab1.downloadScope"
  private(set) var downloadScope: String?
  private(set) var root: URL
  private let monitor = NWPathMonitor()
  var endingSession = false
  private(set) var switchingLibrary = false
  private var connectionEpoch = 0
  private var refreshAfterCurrent = false
  private var currentRefresh: Task<Bool, Never>?
  @ObservationIgnored private var changedStoryFiles = 0
  @ObservationIgnored private var discoveredStories = 0
  private var currentRefreshDownloads = false
  @ObservationIgnored private var newlyCollectedForRefresh: [String: String] = [:]
  private var lastExitCheck: Date?
  @ObservationIgnored private var cachedTokens: [String: String] = [:]
  private func credential() async -> String {
    let host = server
    if let cached = cachedTokens[host] { return cached }
    let value = await disk.credential(host)
    if !value.isEmpty && cachedTokens[host] == nil { cachedTokens[host] = value }
    return cachedTokens[host] ?? value
  }
  private func saveCredential(_ value: String) async {
    let host = server
    cachedTokens[host] = value
    await disk.saveCredential(value, host: host)
  }
  private(set) var usedBytes: Int64 = 0
  private(set) var ready = false
  @ObservationIgnored private var loading: Task<Void, Never>?
  @ObservationIgnored private var fileWork: Task<Void, Never>?
  // JSON payloads live in library.json, which may still be waiting for a coalesced write.
  @ObservationIgnored private var uncheckedPayloadBytes: Int64 = 0
  private let disk = LibraryDisk()
  init() {
    let arguments = ProcessInfo.processInfo.arguments
    if arguments.contains("--ui-testing"), arguments.contains("--reset-ui-library") {
      // URLSession outlives the process. A fresh test library must reject
      // transfers from the previous fixture, just like switching accounts.
      UserDefaults.standard.set(UUID().uuidString, forKey: Self.scopeKey)
    }
    downloadScope = UserDefaults.standard.string(forKey: Self.scopeKey)
    server = UserDefaults.standard.string(forKey: "server") ?? "https://tab1.net"
    budgetGB = UserDefaults.standard.object(forKey: "budgetGB") as? Double ?? 1
    root = URL.applicationSupportDirectory.appending(
      path: ProcessInfo.processInfo.arguments.contains("--ui-testing")
        ? "Tab1UITest" : (UserDefaults.standard.string(forKey: "tab1.libraryFolder") ?? "Tab1Offline"), directoryHint: .isDirectory)
    automatic =
      UserDefaults.standard.object(forKey: "automatic") == nil
      ? true : UserDefaults.standard.bool(forKey: "automatic")
    monitor.pathUpdateHandler = { [weak self] path in
      Task { @MainActor in
        self?.connectivityChanged(connected: path.status == .satisfied)
      }
    }
    BackgroundDownloads.shared.reconnect()
    Task { await BackgroundDownloads.shared.restoreActivity() }
    monitor.start(queue: DispatchQueue(label: "tab1.network"))
  }
  func load() async {
    if let loading { await loading.value; return }
    if ready { return }
    let reset = ProcessInfo.processInfo.arguments.contains("--ui-testing")
      && ProcessInfo.processInfo.arguments.contains("--reset-ui-library")
    let work = Task {
      let (cached, topics, bytes) = await disk.open(root, reset: reset)
      library = LiveLibrary(cached)
      appTopics = topics
      usedBytes = bytes
      ready = true
      await BackgroundDownloads.shared.recoverArticles(in: self)
    }
    loading = work
    await work.value
    loading = nil
  }
  func setAppTopic(_ id: String, enabled: Bool) {
    if enabled { appTopics.insert(id) } else { appTopics.remove(id) }
    do {
      try JSONEncoder().encode(appTopics).write(
        to: root.appending(path: "app-topics.json"), options: .atomic)
    } catch { lastError = "Could not save app-only topics: \(error.localizedDescription)" }
  }
  func refreshAppTopics() async {
    if busy { refreshAfterCurrent = true } else { await refresh(download: automatic) }
  }
  @ObservationIgnored private let persistence = LibraryPersistence()
  @ObservationIgnored private var pendingDownloadSave: Task<Void, Never>?
  private func persistDownload() {
    guard pendingDownloadSave == nil else { return }
    pendingDownloadSave = Task {
      do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
      persist()
    }
  }
  @ObservationIgnored private var settingsSync: Task<Void, Never>?
  func saveSharedSettings() {
    persist()
    settingsSync?.cancel()
    guard online else { return }
    let epoch = connectionEpoch
    settingsSync = Task {
      do {
        try await Task.sleep(for:.milliseconds(350))
        guard epoch == connectionEpoch else { return }
        try await sync()
      } catch is CancellationError { }
      catch { lastError = error.localizedDescription }
    }
  }
  @ObservationIgnored private var unwrittenArticles: [String: ArticleHandoff] = [:]
  func persist() {
    pendingDownloadSave?.cancel()
    pendingDownloadSave = nil
    guard ready else { return }
    WatchCompanion.shared.changed()
    let articles = unwrittenArticles.filter { library.entries[$0.key]?.article != nil }
    let pushObserver = StoryPush.shared.saveObserver(entries: library.entries)
    persistence.save(library.snapshot, to: root.appending(path: "library.json"),
                     onSaved: { [weak self] at in
      pushObserver?(at)
      guard !articles.isEmpty else { return }
      for trace in articles.values { trace.confirmSave(at: at) }
      Task { @MainActor in
        guard let self else { return }
        for (id, trace) in articles where self.unwrittenArticles[id] === trace {
          self.unwrittenArticles.removeValue(forKey: id)
        }
      }
    }) { [weak self] message in
      Task { @MainActor in self?.lastError = "Could not save the offline library: \(message)" }
    }
  }
  func flushPersistence() async {
    if pendingDownloadSave != nil { persist() }
    await persistence.flush()
    await StoryPush.shared.flushWrites()
  }
  func request<T: Decodable & Sendable>(_ route: String, body: JSONValue? = nil) async throws -> T {
    if route.hasPrefix("account/") && server != "https://tab1.net" { throw URLError(.unsupportedURL) }
    guard let url = URL(string: server + "/api/companion/" + route) else { throw URLError(.badURL) }
    let epoch = connectionEpoch
    var req = URLRequest(url: url)
    req.httpShouldHandleCookies = false
    req.setValue("ios", forHTTPHeaderField: "X-Tab1-Platform")
    req.timeoutInterval = ["sync", "cards", "create"].contains(route) ? 20 : 90
    req.setValue("Bearer " + (await credential()), forHTTPHeaderField: "Authorization")
    let decoded: T = try await Self.send(req, body: body)
    guard epoch == connectionEpoch else { throw CancellationError() }
    return decoded
  }
  @concurrent private static func send<T: Decodable & Sendable>(_ request: URLRequest, body: JSONValue?) async throws -> T {
    var req = request
    if let body {
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try JSONEncoder().encode(body)
    }
    let (data, response) = try await URLSession.shared.data(for: req)
    try Task.checkCancellation()
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      let value = try? JSONDecoder().decode(JSONValue.self, from: data)
      throw NSError(
        domain: "tab1", code: (response as? HTTPURLResponse)?.statusCode ?? 0,
        userInfo: [
          NSLocalizedDescriptionKey: value?["error"].string.isEmpty == false
            ? value!["error"].string : "The server could not complete this request."
        ])
    }
    return try JSONDecoder().decode(T.self, from: data)
  }
  private var creatingProfile: Task<Void, Error>?
  func ensureProfile() async throws {
    if let task = creatingProfile { try await task.value; return }
    let task = Task { try await createMissingProfile() }
    creatingProfile = task
    defer { creatingProfile = nil }
    try await task.value
  }
  private func createMissingProfile() async throws {
    guard await credential().isEmpty else { return }
    let response: SyncResponse = try await request(
      "create", body: .object(["settings": library.settings]))
    await saveCredential(response.token ?? "")
    library.revision = response.revision
  }
  private var syncing: Task<Void, Error>?
  func sync() async throws {
    if let syncing { return try await syncing.value }
    let work = Task { try await performSync() }
    syncing = work
    defer { syncing = nil }
    try await work.value
  }
  private func performSync() async throws {
    try await ensureProfile()
    // Offline scrolling can queue hundreds of changes. Send bounded batches
    // and acknowledge each before draining the next, including new edits.
    var batchLimit = 64
    var conflicts = 0
    while conflicts < 3 {
      try Task.checkCancellation()
      let remote: SyncResponse = try await request("sync")
      let merged = mergePreferences(
        base: library.baseline, local: library.settings, remote: remote.settings ?? .object([:])
      ).object
      let localAtStart = library.settings
      let pendingAtStart = Dictionary(uniqueKeysWithValues: library.pending.prefix(batchLimit).map { ($0.key, $0.value) })
      do {
        let result: SyncResponse
        if pendingAtStart.isEmpty, remote.settings == .object(merged) {
          result = remote
        } else {
          let reading = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(pendingAtStart))
          result = try await request(
            "sync", body: .object([
              "revision": .number(Double(remote.revision)),
              "settings": .object(merged.isEmpty ? ["v": .number(1), "tabs": .object([:]), "custom": .array([])] : merged),
              "reading": reading,
            ]))
        }
        library.settings = mergePreferences(
          base: localAtStart, local: library.settings, remote: result.settings ?? library.settings)
        library.baseline = result.settings ?? library.settings
        library.reading = result.reading
        for (id, value) in result.reading where value.saved && library.entries[id] == nil {
          if let story = value.story { library.collect(story) }
        }
        for (key, value) in pendingAtStart {
          if library.pending[key]?.read == value.read { library.pending[key]?.read = nil }
          if library.pending[key]?.saved == value.saved { library.pending[key]?.saved = nil }
          if library.pending[key]?.read == nil && library.pending[key]?.saved == nil {
            library.pending.removeValue(forKey: key)
          }
        }
        for (key, patch) in library.pending {
          var value = library.reading[key] ?? Reading()
          if let read = patch.read { value.read = read }
          if let saved = patch.saved { value.saved = saved }
          if let story = patch.story { value.story = story }
          library.reading[key] = value
        }
        if library.cards.isEmpty {
          library.beginFeedVisit(latest: true)
        } else {
          library.reconcileUnread()
        }
        library.revision = result.revision
        persist()
        if library.pending.isEmpty { return }
        conflicts = 0
      } catch let error as NSError where error.code == 409 {
        conflicts += 1
      } catch let error as NSError where error.code == 413 && pendingAtStart.count > 1 {
        batchLimit = max(1, pendingAtStart.count / 2)
      }
    }
    throw NSError(
      domain: "tab1", code: 409,
      userInfo: [NSLocalizedDescriptionKey: "Settings changed elsewhere. Please retry sync."])
  }
  func adoptAccount(_ response: SyncResponse, appleUser: String?) async throws {
    guard let token = response.token, !token.isEmpty, response.accountTag != nil else {
      throw URLError(.cannotParseResponse)
    }
    connectionEpoch += 1
    if let tag = response.accountTag {
      let saved = UserDefaults.standard.string(forKey: "tab1.folder." + tag)
      if let saved, saved != root.lastPathComponent {
        await switchLibrary(to: saved)
      }
      UserDefaults.standard.set(root.lastPathComponent, forKey: "tab1.folder." + tag)
      UserDefaults.standard.set(tag, forKey: "tab1.activeAccount")
    }
    await disk.saveCredential(appleUser ?? "", host: "https://tab1.net#apple-user")
    await saveCredential(token)
    setSignInProvider(response.signInProvider)
    accountActive = true
    UserDefaults.standard.set(true, forKey: "tab1.accountActive")
    library.settings = response.settings ?? .object([:])
    library.baseline = library.settings
    library.revision = response.revision
    library.reading = response.reading
    library.beginFeedVisit(latest: true)
    library.pending = [:]
    for (key, state) in response.reading where state.saved && library.entries[key] == nil {
      if let story = state.story { library.collect(story) }
    }
    persist()
    if busy { refreshAfterCurrent = true } else { requestHomeRefresh() }
  }

  private func switchLibrary(to folder: String) async {
    await load()
    let previousScope = downloadScope
    unwrittenArticles.removeAll()
    StoryPush.shared.accountChanged()
    switchingLibrary = true
    newlyCollectedForRefresh.removeAll()
    lastExitCheck = nil
    defer { switchingLibrary = false }
    connectionEpoch += 1
    downloadScope = UUID().uuidString
    UserDefaults.standard.set(downloadScope, forKey: Self.scopeKey)
    await BackgroundDownloads.shared.cancelAccountTasks(previousScope: previousScope)
    while busy || syncing != nil { try? await Task.sleep(for: .milliseconds(50)) }
    await fileWork?.value
    fileWork = nil
    await flushPersistence()
    root = URL.applicationSupportDirectory.appending(path:folder, directoryHint:.isDirectory)
    UserDefaults.standard.set(folder, forKey: "tab1.libraryFolder")
    let (cached, _, bytes) = await disk.open(root, reset:false)
    library = LiveLibrary(cached)
    savedFirstAttemptArticles = 0
    downloadActivity = [:]
    transfersByStory = [:]
    usedBytes = bytes
    if let topics = try? JSONEncoder().encode(appTopics) { try? topics.write(to: root.appending(path:"app-topics.json"), options:.atomic) }
  }

  func leaveAccount(deleting: Bool = false) async {
    guard accountActive, !switchingLibrary else { return }
    let oldRoot = root
    let tag = UserDefaults.standard.string(forKey: "tab1.activeAccount")
    await switchLibrary(to: "Tab1Offline-" + UUID().uuidString)
    if deleting {
      await disk.discard(oldRoot)
      if let tag { UserDefaults.standard.removeObject(forKey: "tab1.folder." + tag) }
    }
    UserDefaults.standard.removeObject(forKey: "tab1.activeAccount")
    await disk.saveCredential("", host: "https://tab1.net#apple-user")
    await saveCredential("")
    setSignInProvider(nil)
    accountActive = false
    UserDefaults.standard.removeObject(forKey: "tab1.accountActive")
    persist()
    requestHomeRefresh()
  }
  func checkAppleCredential() async {
    guard accountActive else { return }
    let epoch = connectionEpoch
    let user = await disk.credential("https://tab1.net#apple-user")
    guard !user.isEmpty,
      let state = try? await ASAuthorizationAppleIDProvider().credentialState(forUserID: user),
      epoch == connectionEpoch, state == .revoked || state == .notFound else { return }
    let _: JSONValue? = try? await request("account/signout", body: .object([:]))
    guard epoch == connectionEpoch else { return }
    await leaveAccount()
  }
  func pair(_ value: String) async {
    guard !accountActive else { lastError = "Sign out before switching to a QR connection."; return }

    await load()
    do {
      guard let url = URLComponents(string: value), url.scheme == "tab1", url.host == "pair",
        let code = url.queryItems?.first(where: { $0.name == "code" })?.value,
        let target = url.queryItems?.first(where: { $0.name == "server" })?.value,
        let targetURL = URL(string: target), ["https", "http"].contains(targetURL.scheme ?? ""),
        targetURL.user == nil, targetURL.password == nil
      else { throw URLError(.badURL) }
      connectionEpoch += 1
      let oldServer = server
      server = target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      do {
        let result: SyncResponse = try await request(
          "claim", body: .object(["code": .string(code)]))
        UserDefaults.standard.set(UUID().uuidString, forKey: "tab1.watchPairing")
        await saveCredential(result.token ?? "")
        library.settings = result.settings ?? .object([:])
        library.baseline = library.settings
        library.reading = result.reading
        library.beginFeedVisit(latest: true)
        for (id, value) in result.reading where value.saved && library.entries[id] == nil {
          if let story = value.story { library.collect(story) }
        }
        library.pending = [:]
        library.revision = result.revision
        persist()
      } catch {
        server = oldServer
        throw error
      }
      if busy { refreshAfterCurrent = true } else { await refresh(download: automatic) }
    } catch { lastError = error.localizedDescription }
  }
  func setReading(_ story: Story, read: Bool? = nil, saved: Bool? = nil) {
    updateReading(story, read: read, saved: saved)
    persist()
    Task { try? await sync() }
  }
  private var scrollSync: Task<Void, Never>?
  func markScrolledRead(_ ids: Set<String>) {
    guard recordRead(ids) else { return }
    scrollSync?.cancel()
    scrollSync = Task {
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
      if online { try? await sync() }
    }
  }
  func applyWatchReads(_ reads: [WatchRead]) {
    var changed = false
    for read in reads where library.reading[read.id]?.read != true {
      let story = library.entries[read.id]?.story ?? Story(title: read.title, link: read.id, source: read.source)
      updateReading(story, read: true, saved: nil)
      changed = true
    }
    if changed {
      persist()
      if online { Task { try? await sync() } }
    }
  }
  func markRead(_ ids: Set<String>) {
    if recordRead(ids), online { Task { try? await sync() } }
  }
  private func recordRead(_ ids: Set<String>) -> Bool {
    let stories = ids.compactMap { library.reading[$0]?.read == true ? nil : library.entries[$0]?.story }
    guard !stories.isEmpty else { return false }
    for story in stories { updateReading(story, read: true, saved: nil) }
    persist()
    return true
  }
  private func updateReading(_ story: Story, read: Bool?, saved: Bool?) {
    var value = library.reading[story.link] ?? Reading()
    if let read { value.read = read }
    if read == false { library.showUnread(story.id) }
    if let saved { value.saved = saved }
    var metadata = story
    metadata.excerpt = nil
    metadata.summary = nil
    value.story = metadata
    library.reading[story.link] = value
    var patch = library.pending[story.link] ?? ReadingPatch()
    if let read { patch.read = read }
    if let saved { patch.saved = saved }
    patch.story = metadata
    library.pending[story.link] = patch
  }
  func refreshAccountPreferences() async {
    guard accountActive, online, !busy else { return }
    let previous = library.settings
    let epoch = connectionEpoch
    do {
      try await sync()
      if epoch == connectionEpoch && previous != library.settings {
        await refresh(download: automatic)
      }
    } catch { /* The cached homepage stays usable until the next refresh. */ }
  }
  func pushPreferencesChanged() {
    guard server == "https://tab1.net", !switchingLibrary else { return }
    if busy { refreshAfterCurrent = true } else { requestHomeRefresh() }
  }
  func requestHomeRefresh() {
    // SwiftUI owns the gesture lifetime. Keep the library update alive across navigation.
    guard !busy, !switchingLibrary else { return }
    Task { await refresh(download: automatic) }
  }
  func refreshInBackground(leavingApp: Bool = false) async -> UIBackgroundFetchResult {
    await load()
    guard !Task.isCancelled, !switchingLibrary else { return .failed }
    let epoch = connectionEpoch
    let oldCards = library.cards
    let discoveries = discoveredStories
    let previousFiles = changedStoryFiles
    async let cached: Void = queueCachedArticles(firstAttemptsOnly: true)
    let updated = await refreshBackgroundCards(leavingApp: leavingApp)
    await cached
    guard epoch == connectionEpoch, !Task.isCancelled else { return .failed }
    if !updated && automatic { await queueCachedArticles(firstAttemptsOnly: false) }
    guard epoch == connectionEpoch, !Task.isCancelled else { return .failed }
    let changed = oldCards != library.cards || discoveredStories != discoveries || previousFiles != changedStoryFiles
    let result: UIBackgroundFetchResult = updated ? (changed ? .newData : .noData) : .failed
    DownloadDiagnostics.shared.event("Background story check: cards changed=\(oldCards != library.cards), new stories=\(discoveredStories - discoveries), changed story files=\(changedStoryFiles - previousFiles), result=\(result.diagnosticName)", retaining: .discovery)
    await BackgroundDownloads.shared.logQueue("background check ended")
    return epoch == connectionEpoch && !Task.isCancelled ? result : .failed
  }

  private func refreshBackgroundCards(leavingApp: Bool) async -> Bool {
    if let currentRefresh {
      DownloadDiagnostics.shared.event("Background check joined an existing refresh")
      if leavingApp { lastExitCheck = .now }
      let needsDownloads = automatic && !currentRefreshDownloads
      let epoch = connectionEpoch
      let updated = await currentRefresh.value
      guard updated, !Task.isCancelled, epoch == connectionEpoch, !switchingLibrary else { return false }
      if needsDownloads && automatic { await downloadEntries(background: true) }
      return !Task.isCancelled
    }
    guard automatic || needsRefreshRetry else {
      DownloadDiagnostics.shared.event("Skipped card check: automatic downloads off, no refresh retry")
      return true
    }
    guard online else {
      DownloadDiagnostics.shared.event("Skipped card check: offline")
      return false
    }
    if leavingApp {
      // Rapid app switches should share a check, even when no new stories arrive.
      if !needsRefreshRetry, let lastExitCheck,
         Date.now.timeIntervalSince(lastExitCheck) < BackgroundRefreshSchedule.interval {
        DownloadDiagnostics.shared.event("Skipped repeat exit check within 15 minutes")
        return true
      }
      lastExitCheck = .now
    }
    return await refresh(download: automatic, refreshWeather: false, background: true)
  }
  @discardableResult func refresh(download: Bool = true, refreshWeather: Bool = true, background: Bool = false) async -> Bool {
    await load()
    guard !Task.isCancelled, !switchingLibrary else { return false }
    if let currentRefresh { return await currentRefresh.value }
    currentRefreshDownloads = download
    let work = Task { await performRefresh(download: download, refreshWeather: refreshWeather, background: background) }
    currentRefresh = work
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: { work.cancel() }
  }
  private func performRefresh(download: Bool, refreshWeather: Bool, background: Bool) async -> Bool {
    retryTask?.cancel()
    retryTask = nil
    lastError = nil
    defer {
      newlyCollectedForRefresh.removeAll()
      currentRefresh = nil
      BackgroundRefresh.schedule(online: online)
      if refreshAfterCurrent {
        refreshAfterCurrent = false
        Task { await refresh(download: automatic) }
      }
    }
    var stage = "sync"
    let started = ContinuousClock.now
    DownloadDiagnostics.shared.event("Refresh started: download=\(download), online=\(online), last cards=\(library.updated?.ISO8601Format() ?? "never"), pending articles=\(pendingStoryDownloads)")
    homeLog.notice("Refresh started cachedCards=\(self.library.cards.count) online=\(self.online)")
    do {
      try Task.checkCancellation()
      message = "Syncing your cards…"
      try await sync()
      try Task.checkCancellation()
      stage = "cards"
      DownloadDiagnostics.shared.event("Sync finished; requesting cards")
      message = "Updating stories…"
      let requestedSettings = library.settings
      var cardRequest: [String: JSONValue] = [
        "settings": requestedSettings, "appTopics": .array(appTopics.sorted().map { .string($0) })]
      if server == "https://tab1.net" { cardRequest["storyPush"] = StoryPush.shared.configuration(enabled: automatic, entries: library.entries) }
      let snapshot: Snapshot = try await request("cards", body: .object(cardRequest))
      if cardRequest["storyPush"] != nil {
        DownloadDiagnostics.shared.event("Story push registration confirmed=\(snapshot.pushRegistered == true), automatic=\(automatic)")
        if let last = snapshot.lastStoryPush {
          DownloadDiagnostics.shared.event("Server APNs acceptance batch=\(last.batch), accepted=\(last.accepted)")
        }
      }
      try Task.checkCancellation()
      homeLog.notice("Cards received cards=\(snapshot.cards.count) stories=\(snapshot.cards.reduce(0) { $0 + $1.items.count }) elapsed=\(String(describing: started.duration(to: .now)), privacy: .public)")
      var newlyDiscovered = 0
      var cards = snapshot.cards
      for index in cards.indices {
        for item in cards[index].items.indices {
          var story = cards[index].items[item]
          let existing = library.entries[story.id]
          if story.summary == nil {
            story.summary = existing?.story.summary
          }
          cards[index].items[item] = story
          if existing == nil {
            newlyDiscovered += 1
            newlyCollectedForRefresh[story.id] = "new from cards"
          }
          library.collect(story, group: FeedGroup(card: cards[index]))
        }
      }
      DownloadDiagnostics.shared.event("Cards received: \(cards.count) cards, \(newlyDiscovered) newly discovered stories", retaining: .discovery)
      if let pending = snapshot.pendingStories, automatic {
        let missingBodies = pending.reduce(0) { $0 + (library.entries[$1.id]?.article == nil ? 1 : 0) }
        DownloadDiagnostics.shared.event("Server pending stories=\(pending.count), missing article body=\(missingBodies), already in library=\(pending.count - missingBodies)", retaining: .discovery)
        StoryPush.shared.pendingLinks = Set(pending.map(\.id))
        for story in pending where library.entries[story.id] == nil {
          newlyCollectedForRefresh[story.id] = "new from server pending"
          library.collect(story)
        }
      }
      discoveredStories += newlyCollectedForRefresh.count
      library.cards = cards
      library.settings = mergePreferences(base: requestedSettings, local: library.settings, remote: snapshot.settings)
      library.catalogue = snapshot.catalogue
      let oldPhoto = library.backdrop?["url"].string
      library.backdrop = snapshot.backdrop
      if oldPhoto != snapshot.backdrop?["url"].string { library.backdropFile = nil }
      if !background { await queueBackdropIfNeeded() }
      if !LocalWeather.shared.enabled { library.weather = snapshot.weather ?? .null }
      needsRefreshRetry = !online
      retryDelay = 5
      library.updated = .now
      persist()
      message = "Cards updated"
      async let weather: Void = refreshWeather ? LocalWeather.shared.refresh() : ()
      if download {
        stage = "queueing files"
        await downloadEntries(background: background)
        DownloadDiagnostics.shared.event("Card download pass ended: pending articles=\(pendingStoryDownloads), cancelled=\(Task.isCancelled)")
      }
      await weather
      try Task.checkCancellation()
      return true
    } catch {
      let failure = error as NSError
      DownloadDiagnostics.shared.event("Refresh interrupted at \(stage): \(failure.domain) \(failure.code)", retaining: .discovery)
      if error is CancellationError || (failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled) {
        if automatic && !switchingLibrary { needsRefreshRetry = true }
        message = library.cards.isEmpty ? "Pull to refresh" : "Showing your saved library"
        return false
      }
      homeLog.error("Refresh failed stage=\(stage, privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code) cachedCards=\(self.library.cards.count)")
      let transientNetwork = failure.domain == NSURLErrorDomain && [
        URLError.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
        .dnsLookupFailed, .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff
      ].contains { $0.rawValue == failure.code }
      if transientNetwork || (failure.domain == "tab1" && [408, 429, 500, 502, 503, 504].contains(failure.code)) {
        retryRefreshLater()
        message = online ? "Couldn’t update stories. Retrying automatically…" : "Waiting for connection"
        return false
      }
      needsRefreshRetry = false
      lastError = error.localizedDescription
      message =
        library.cards.isEmpty
        ? "Connect to download your first stories" : "Showing your saved library"
      return false
    }
  }
  private func downloadCandidates() async -> [String] {
    await Self.downloadCandidates(in: library.snapshot, pending: StoryPush.shared.pendingLinks)
  }
  @concurrent private static func downloadCandidates(in library: Library, pending: Set<String>) async -> [String] {
    let current = library.cards.flatMap(\.items).map(\.id)
    let saved = library.entries.keys.filter { library.reading[$0]?.saved == true }
    let upgrades = library.entries.values.filter { $0.article?.needsImageUpgrade == true }.map(\.id)
    let cutoff = Date.now.addingTimeInterval(-7 * 86400)
    let repairs = library.entries.values.filter { ($0.error != nil || $0.article == nil) && $0.collected > cutoff }.map(\.id)
    var seen = Set<String>()
    return (current + saved + Array(pending) + upgrades + repairs).filter { seen.insert($0).inserted }
  }

  var pendingStoryDownloads: Int { pendingArticles(includeRetries: true) }
  var firstAttemptStoryDownloads: Int { pendingArticles(includeRetries: false) }
  var pendingImages: Int { downloadActivity.values.count { $0.kind == "image" } }

  private func pendingArticles(includeRetries: Bool) -> Int {
    downloadActivity.values.count { activity in
      guard activity.kind == "article", includeRetries || !activity.retrying, let entry = library.entries[activity.story] else { return false }
      return entry.article == nil && (includeRetries || entry.failures?["article"] == nil)
    }
  }

  var downloadedStoryCount: Int { library.entries.values.count { $0.article != nil } }

  private func downloadEntries(background: Bool) async {
    let epoch = connectionEpoch
    let ids = await downloadCandidates()
    guard !Task.isCancelled, epoch == connectionEpoch, !switchingLibrary else { return }
    beginScheduling()
    defer { schedulingDepth -= 1 }
    if background || UIApplication.shared.applicationState == .background {
      await queueCachedArticles(firstAttemptsOnly: true)
    }
    for id in ids {
      if Task.isCancelled || switchingLibrary || connectionEpoch != epoch { return }
      await Task.yield()
      await download(id, automaticRetry: true, background: background)
    }
    await withFileWork { await self.prune() }
    persist()
  }
  private func queueCachedArticles(firstAttemptsOnly: Bool) async {
    guard automatic else { return }
    let epoch = connectionEpoch
    for id in await downloadCandidates() {
      guard automatic, !Task.isCancelled, !switchingLibrary, connectionEpoch == epoch else { return }
      guard let entry = library.entries[id] else { continue }
      if firstAttemptsOnly && (entry.article != nil || entry.failures?["article"] != nil || entry.retryAfter?["article"] != nil) { continue }
      if entry.article == nil { await queueArticle(entry, automaticRetry: true) }
    }
  }

  private func queueArticle(_ entry: Entry, automaticRetry: Bool) async {
    guard entry.article == nil || entry.article?.needsImageUpgrade == true else { return }
    if automaticRetry && entry.blocksAutomaticArticleRetry { return }
    let after = automaticRetry ? entry.retryAfter?["article"] : nil
    let earliest = DownloadRetry.legacyRetryDate(message: entry.failures?["article"] ?? entry.error, after: after)
    guard earliest != nil || (after ?? .distantPast) <= .now else { return }
    let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+#"))
    guard let q = entry.id.addingPercentEncoding(withAllowedCharacters: allowed),
          let url = URL(string: server + "/api/companion/article?url=" + q) else { return }
    let epoch = connectionEpoch
    let token = await credential()
    guard epoch == connectionEpoch, !Task.isCancelled else { return }
    var descriptor = DownloadDescriptor(story: entry.id, kind: "article")
    if entry.article != nil { descriptor.articleOrigin = "extraction upgrade" }
    else if entry.failures?["article"] != nil || entry.retryAfter?["article"] != nil { descriptor.articleOrigin = "previous article failure" }
    else if let origin = newlyCollectedForRefresh[entry.id] { descriptor.articleOrigin = origin }
    else { descriptor.articleOrigin = "existing unsaved article" }
    await BackgroundDownloads.shared.enqueue(url: url, token: token, descriptor: descriptor, earliest: earliest)
  }

  func downloadStatus(_ id: String) -> String? {
    guard let counts = transfersByStory[id] else { return nil }
    return counts.retrying > 0 ? "Retry queued automatically…" : "Downloading…"
  }
  var failedDownloadIDs: [String] {
    library.entries.values.filter { $0.error != nil }.map(\.id).sorted()
  }
  var retryableDownloadIDs: [String] {
    failedDownloadIDs.filter { downloadStatus($0) == nil }
  }
  func retryFailedDownloads() async {
    beginScheduling()
    defer { schedulingDepth -= 1 }
    for id in retryableDownloadIDs {
      guard !Task.isCancelled else { break }
      await download(id)
    }
  }
  func download(_ id: String, automaticRetry: Bool = false, background: Bool = false) async {
    guard let entry = library.entries[id] else { return }
    beginScheduling()
    defer { schedulingDepth -= 1 }
    let deferImages = background || UIApplication.shared.applicationState == .background
    if !deferImages || entry.article == nil { await queueArticle(entry, automaticRetry: automaticRetry) }
    if !automaticRetry || (entry.retryAfter?["comments"] ?? .distantPast) <= .now,
      entry.discussion == nil || entry.failures?["comments"] != nil {
      await downloadComments(id)
    }
    if !deferImages { await queueImages(id, automaticRetry: automaticRetry) }
    if !automaticRetry && online { _ = try? await refreshSummary(entry.story) }
  }
  func refreshSummary(_ story: Story, background: Bool = false) async throws -> StorySummary {
    guard var components = URLComponents(string: server + "/api/summary") else { throw URLError(.badURL) }
    components.queryItems = [URLQueryItem(name: "url", value: story.link)]
    if background { components.queryItems?.append(URLQueryItem(name: "background", value: "1")) }
    if let thread = story.commentsUrl { components.queryItems?.append(URLQueryItem(name: "thread", value: thread)) }
    guard let url = components.url else { throw URLError(.badURL) }
    let (data, response) = try await URLSession.shared.data(from: url)
    let summary: StorySummary
    switch (response as? HTTPURLResponse)?.statusCode {
    case 200: summary = try JSONDecoder().decode(StorySummary.self, from: data)
    case 404 where background: summary = StorySummary(unavailable: true, pending: false)
    default: throw URLError(.badServerResponse)
    }
    try Task.checkCancellation()
    if library.entries[story.id]?.story.summary != summary {
      library.entries[story.id]?.story.summary = summary
      persist()
    }
    return summary
  }
  func downloadComments(_ id: String, allComments: Bool = false, refresh: Bool = false) async {
    let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+#"))
    if let entry = library.entries[id],
      let link = entry.story.commentsUrl,
      let q = link.addingPercentEncoding(withAllowedCharacters: allowed),
      let url = URL(
        string: server
          + "/api/companion/comments?url=\(q)&all=\(allComments || (entry.discussion?.comments.count ?? 0) > 500)&refresh=\(refresh)"
      )
    {
      await BackgroundDownloads.shared.enqueue(
        url: url, token: await credential(), descriptor: DownloadDescriptor(story: id, kind: "comments"))
    }
  }
  private func queueBackdropIfNeeded() async {
    guard UIApplication.shared.applicationState != .background, library.backdropFile == nil,
          let remote = library.backdrop?["url"].string, let url = URL(string: remote) else { return }
    await BackgroundDownloads.shared.enqueue(url: url, token: nil,
      descriptor: DownloadDescriptor(story: "_backdrop", kind: "backdrop", remote: remote))
  }

  func resumeForegroundImages() async {
    await load()
    let epoch = connectionEpoch
    await BackgroundDownloads.shared.resumeForegroundImageTransfers()
    guard !Task.isCancelled, !switchingLibrary, epoch == connectionEpoch else { return }
    await queueBackdropIfNeeded()
    guard automatic else { return }
    let missing = await Self.missingImages(in: library.entries)
    for id in missing {
      await Task.yield()
      guard automatic, !Task.isCancelled, !switchingLibrary, epoch == connectionEpoch,
            UIApplication.shared.applicationState == .active else { return }
      await queueImages(id)
    }
  }

  @concurrent private static func missingImages(in entries: [String: Entry]) async -> [String] {
    entries.values.compactMap { entry in
      entry.requiredImages.isSubset(of: entry.assets.keys) ? nil : entry.id
    }
  }

  private func queueImages(_ id: String, automaticRetry: Bool = true) async {
    guard let entry = library.entries[id] else { return }
    let images = (entry.article?.images ?? []) + [entry.story.image].compactMap { $0 }
    for remote in Set(images) where entry.assets[remote] == nil {
      guard !Task.isCancelled, UIApplication.shared.applicationState != .background else { return }
      if automaticRetry, (entry.retryAfter?["image:" + remote] ?? .distantPast) > .now { continue }
      guard let url = URL(string: remote, relativeTo: URL(string: server))?.absoluteURL,
        ["http", "https"].contains(url.scheme ?? "")
      else { continue }
      await BackgroundDownloads.shared.enqueue(
        url: url, token: nil,
        descriptor: DownloadDescriptor(story: id, kind: "image", remote: remote))
    }
  }
  func installRecoveredArticle(_ descriptor: DownloadDescriptor, from file: URL, handoff: ArticleHandoff) async {
    await applyDownload(descriptor, file: file, status: 200, mime: nil, handoff: handoff)
  }

  func receiveDownload(_ descriptor: DownloadDescriptor, file: URL, status: Int, mime: String?, handoff: ArticleHandoff? = nil)
    async
  {
    await load()
    await withFileWork {
      await self.applyDownload(descriptor, file: file, status: status, mime: mime, handoff: handoff)
      if handoff?.directory == nil { await self.disk.discard(file) }
    }
    if descriptor.kind == "article", descriptor.scope == downloadScope { await queueImages(descriptor.story) }
  }

  // Keep quota checks, eviction and installation ordered while the UI remains interactive.
  private func withFileWork(_ operation: @escaping @MainActor () async -> Void) async {
    let previous = fileWork
    let work = Task {
      await previous?.value
      await operation()
    }
    fileWork = work
    await work.value
  }

  private func applyDownload(_ descriptor: DownloadDescriptor, file: URL, status: Int, mime: String?, handoff: ArticleHandoff?) async {
    guard descriptor.scope == downloadScope, !switchingLibrary else { return }
    let backdrop = descriptor.kind == "backdrop"
    if backdrop {
      guard descriptor.remote == library.backdrop?["url"].string else { return }
    } else if library.entries[descriptor.story] == nil && handoff?.directory == nil { return }
    do {
      let bytes = try await disk.size(file)
      guard status == 200, bytes < 20_000_000,
            await makeRoom(bytes, protecting: descriptor.story) else {
        throw NSError(domain: "tab1", code: 507, userInfo: [
          NSLocalizedDescriptionKey: "Storage limit reached; increase the limit in Settings."])
      }
      let payload = try await disk.install(descriptor, file: file, root: root, mime: mime)
      usedBytes = await disk.usage(root)
      if backdrop {
        guard descriptor.remote == library.backdrop?["url"].string else { return }
        library.backdropFile = "backdrop.image"
        backdropGeneration += 1
        persistDownload()
        return
      }
      if library.entries[descriptor.story] == nil, case .article(let article) = payload {
        library.collect(Story(title: article.title, link: descriptor.story))
      }
      guard var entry = library.entries[descriptor.story] else { return }
      switch payload {
      case .article(let article):
        if entry.article == nil, entry.failures?["article"] == nil, (descriptor.retryAttempt ?? 0) == 0 {
          savedFirstAttemptArticles += 1
        }
        if entry.article == nil { StoryPush.shared.installed(entry.id) }
        if let handoff { unwrittenArticles[entry.id] = handoff }
        if entry.article?.html != article.html || entry.article?.title != article.title || entry.article?.images != article.images {
          changedStoryFiles += 1
        }
        entry.article = article
        library.lastArticleDownload = .now
        uncheckedPayloadBytes += bytes
      case .comments(let discussion):
        if entry.discussion?.comments != discussion.comments || entry.discussion?.total != discussion.total || entry.discussion?.complete != discussion.complete {
          changedStoryFiles += 1
        }
        entry.discussion = discussion
        uncheckedPayloadBytes += bytes
      case .image(let name):
        if let remote = descriptor.remote { entry.assets[remote] = name }
      }
      if descriptor.kind == "article" { entry.automaticArticleRetryBlocked = false }
      entry.retryAfter?.removeValue(forKey: descriptor.failureKey)
      entry.failures?.removeValue(forKey: descriptor.failureKey)
      if descriptor.kind == "image" { entry.failures?.removeValue(forKey: "image") }
      entry.error = entry.failures?.values.sorted().first
      library.entries[descriptor.story] = entry
      persistDownload()
    } catch {
      if error is DecodingError, let directory = handoff?.directory {
        // A malformed response cannot be installed on a later launch.
        await disk.discard(directory)
      }
      if backdrop { lastError = "Could not save the daily photograph" }
      else { downloadFailed(descriptor, error: error.localizedDescription) }
    }
  }
  func downloadFailed(_ descriptor: DownloadDescriptor, error: String, cooldown: TimeInterval = 3600, terminal: Bool = false) {
    if descriptor.kind == "article" { library.entries[descriptor.story]?.automaticArticleRetryBlocked = terminal }
    var dates = library.entries[descriptor.story]?.retryAfter ?? [:]
    dates[descriptor.failureKey] = Date.now.addingTimeInterval(cooldown)
    library.entries[descriptor.story]?.retryAfter = dates
    var failures = library.entries[descriptor.story]?.failures ?? [:]
    failures[descriptor.failureKey] = error
    library.entries[descriptor.story]?.failures = failures
    library.entries[descriptor.story]?.error = error
    persistDownload()
  }
  private func makeRoom(_ bytes: Int64, protecting story: String) async -> Bool {
    usedBytes = await disk.usage(root)
    if usedBytes + uncheckedPayloadBytes + bytes < Int64(budgetGB * 1_000_000_000) { return true }
    // Settle outstanding writes before evicting anything.
    await flushPersistence()
    uncheckedPayloadBytes = 0
    usedBytes = await disk.usage(root)
    if usedBytes + bytes < Int64(budgetGB * 1_000_000_000) { return true }
    let current = Set(library.cards.flatMap(\.items).map(\.id))
    let candidates = library.entries.values.filter {
      $0.id != story && !current.contains($0.id) && library.reading[$0.id]?.saved != true
    }.sorted { $0.collected < $1.collected }
    for entry in candidates {
      guard library.reading[entry.id]?.saved != true,
            !library.cards.contains(where: { $0.items.contains(where: { $0.id == entry.id }) })
      else { continue }
      library.removeEntry(entry.id)
      let retained = Set(library.entries.values.flatMap { $0.assets.values })
      let files = Set(entry.assets.values).subtracting(retained).union([fileID(entry.id) + ".html"])
      await disk.remove(files, root: root)
      persist()
      await flushPersistence()
      usedBytes = await disk.usage(root)
      if usedBytes + bytes < Int64(budgetGB * 1_000_000_000) { return true }
    }
    return false
  }
  private func prune() async {
    guard online else { return }
    let current = Set(library.cards.flatMap(\.items).map(\.id))
    let cutoff = Date.now.addingTimeInterval(-7 * 86400)
    var files = Set<String>()
    for (id, entry) in library.entries
    where !current.contains(id) && library.reading[id]?.saved != true && entry.collected < cutoff {
      library.removeEntry(id)
      files.insert(fileID(id) + ".html")
    }
    let retained = Set(library.entries.values.flatMap { $0.assets.values })
    usedBytes = await disk.prune(root, files: files, retained: retained)
  }
  func toggleProfile(_ category: String, id: String) {
    var settings = library.settings
    var profile = settings["profile"]
    var values = profile[category].array.map(\.string)
    if values.contains(id) { values.removeAll { $0 == id } } else { values.append(id) }
    profile[category] = .array(values.map(JSONValue.string))
    settings["profile"] = profile
    library.settings = settings
    saveSharedSettings()
  }
}
enum Keychain {
  static func query(_ server: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "tab1.companion",
      kSecAttrAccount as String: server,
    ]
  }
  static func read(server: String) -> String {
    #if targetEnvironment(simulator)
      return UserDefaults.standard.string(forKey: "simulator-token:" + server) ?? ""
    #else
      var q = query(server)
      q[kSecReturnData as String] = true
      var result: CFTypeRef?
      guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
        let data = result as? Data
      else { return "" }
      return String(data: data, encoding: .utf8) ?? ""
    #endif
  }
  static func save(_ value: String, server: String) {
    #if targetEnvironment(simulator)
      UserDefaults.standard.set(value, forKey: "simulator-token:" + server)
    #else
      SecItemDelete(query(server) as CFDictionary)
      var q = query(server)
      q[kSecValueData as String] = Data(value.utf8)
      q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      SecItemAdd(q as CFDictionary, nil)
    #endif
  }
}
@MainActor enum BackgroundRefresh {
  nonisolated private static let refreshID = "tab1.dev.skynolimit.refresh"
  nonisolated private static let processingID = "tab1.dev.skynolimit.processing"
  private static var scheduling: Task<Void, Never>?

  static func logForegroundRequests() async {
    let pending = await BGTaskScheduler.shared.pendingTaskRequests()
    let requests = pending.map { "\($0.identifier) eligible \($0.earliestBeginDate?.ISO8601Format() ?? "immediately")" }.sorted()
    DownloadDiagnostics.shared.event("Scheduler requests observed on activation: \(requests.isEmpty ? "none" : requests.joined(separator: ", "))")
  }

  static func register() {
    for id in [refreshID, processingID] {
      let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main, launchHandler: { task in
        MainActor.assumeIsolated { run(task) }
      })
      DownloadDiagnostics.shared.event("Register \(id): \(registered)")
      if !registered {
        homeLog.error("Could not register background task \(id, privacy: .public)")
      }
    }
  }
  private static func run(_ task: BGTask) {
    let store = LibraryStore.shared
    DownloadDiagnostics.shared.conditions("iOS granted \(task.identifier), online=\(store.online), automatic=\(store.automatic)")
    // Replace the consumed request even if iOS expires this grant during sync.
    let next = schedule(online: store.online, replacing: task.identifier)
    var completed = false
    func finish(_ success: Bool) {
      guard !completed else { return }
      completed = true
      DownloadDiagnostics.shared.event("Completed \(task.identifier): success=\(success)")
      task.setTaskCompleted(success: success)
    }
    let work = Task {
      let success = await store.refreshInBackground()
      await store.flushPersistence()
      await next.value
      finish(success != .failed && !Task.isCancelled && !store.needsRefreshRetry && store.lastError == nil)
    }
    task.expirationHandler = { @Sendable in
      work.cancel()
      Task { @MainActor in
        DownloadDiagnostics.shared.event("Grant expired: \(task.identifier)")
        finish(false)
      }
    }
  }
  @discardableResult static func schedule(online: Bool, replacing consumed: String? = nil) -> Task<Void, Never> {
    let defaults = UserDefaults.standard
    let plan = BackgroundRefreshSchedule(
      automatic: defaults.object(forKey: "automatic") == nil || defaults.bool(forKey: "automatic"),
      retry: defaults.bool(forKey: "needsRefreshRetry"), online: online)
    let previous = scheduling
    let work = Task.detached(priority: .utility) {
      await previous?.value
      let scheduler = BGTaskScheduler.shared
      guard let plan else {
        await DownloadDiagnostics.shared.event("Cancelled pending scheduler requests: automatic downloads and refresh retry off")
        for id in [refreshID, processingID] { scheduler.cancel(taskRequestWithIdentifier: id) }
        return
      }
      let pending = await scheduler.pendingTaskRequests()
      let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
      refresh.earliestBeginDate = plan.refreshDate
      let processing = BGProcessingTaskRequest(identifier: processingID)
      processing.requiresNetworkConnectivity = true
      processing.earliestBeginDate = plan.processingDate
      for request in [refresh, processing] as [BGTaskRequest] {
        if request.identifier != consumed,
           let existing = pending.first(where: { $0.identifier == request.identifier }),
           !BackgroundRefreshSchedule.shouldAdvance(pending: existing.earliestBeginDate, to: request.earliestBeginDate) {
          await DownloadDiagnostics.shared.event("Kept \(existing.identifier), eligible \(existing.earliestBeginDate?.ISO8601Format() ?? "immediately")")
          continue
        }
        do {
          if #available(iOS 27, *) { try await scheduler.submitTaskRequest(request) }
          else { try scheduler.submit(request) }
          await DownloadDiagnostics.shared.event("Submitted \(request.identifier), eligible \(request.earliestBeginDate?.ISO8601Format() ?? "immediately")")
        } catch {
          let failure = error as NSError
          await DownloadDiagnostics.shared.event("Scheduler rejected \(request.identifier): \(failure.domain) \(failure.code)")
          homeLog.error("Could not schedule \(request.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
      }
    }
    scheduling = work
    return work
  }
}

// Serializes filesystem work off the main actor. Only library.json changes size with
// each persistence write, so quota checks need one stat between inventory scans.
private actor LibraryDisk {
  enum Payload {
    case article(Article), comments(Discussion), image(String)
  }
  private var otherBytes: Int64 = 0

  func credential(_ host: String) -> String { Keychain.read(server: host) }
  func saveCredential(_ value: String, host: String) { Keychain.save(value, server: host) }

  func size(_ file: URL) throws -> Int64 {
    Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
  }

  func open(_ directory: URL, reset: Bool) -> (Library, Set<String>, Int64) {
    var root = directory
    if reset { discard(root) }
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? root.setResourceValues(values)
    let library: Library
    do {
      library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: root.appending(path: "library.json")))
    } catch {
      homeLog.notice("Offline library load: \(error.localizedDescription, privacy: .public)")
      library = Library()
    }
    let topics = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: root.appending(path: "app-topics.json")))) ?? []
    inventory(root)
    return (library, topics, usage(root))
  }

  func usage(_ root: URL) -> Int64 {
    otherBytes + ((try? size(root.appending(path: "library.json"))) ?? 0)
  }
  func discard(_ file: URL) { try? FileManager.default.removeItem(at: file) }
  func remove(_ names: Set<String>, root: URL) {
    for name in names {
      let file = root.appending(path: name)
      let bytes = (try? size(file)) ?? 0
      if (try? FileManager.default.removeItem(at: file)) != nil { otherBytes -= bytes }
    }
  }
  private func inventory(_ root: URL) {
    let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? []
    otherBytes = files.reduce(0) { total, file in
      total + (file.lastPathComponent == "library.json" ? 0 : ((try? size(file)) ?? 0))
    }
  }
  func prune(_ root: URL, files: Set<String>, retained: Set<String>) -> Int64 {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    let unused = names.filter { $0.hasSuffix(".image") && $0 != "backdrop.image" && !retained.contains($0) }
    remove(files.union(unused), root: root)
    inventory(root)
    return usage(root)
  }
  func install(_ descriptor: DownloadDescriptor, file: URL, root: URL, mime: String?) throws -> Payload {
    switch descriptor.kind {
    case "article": return .article(try JSONDecoder().decode(Article.self, from: Data(contentsOf: file)))
    case "comments": return .comments(try JSONDecoder().decode(Discussion.self, from: Data(contentsOf: file)))
    default:
      guard let remote = descriptor.remote, mime?.hasPrefix("image/") == true else {
        throw URLError(.cannotDecodeContentData)
      }
      let backdrop = descriptor.kind == "backdrop"
      let name = backdrop ? "backdrop.image" : fileID(remote) + ".image"
      let destination = root.appending(path: name)
      if backdrop {
        let previous = (try? size(destination)) ?? 0
        let data = try Data(contentsOf: file)
        try data.write(to: destination, options: .atomic)
        otherBytes += Int64(data.count) - previous
      } else if !FileManager.default.fileExists(atPath: destination.path) {
        try FileManager.default.copyItem(at: file, to: destination)
        otherBytes += try size(destination)
      }
      return .image(name)
    }
  }
}
