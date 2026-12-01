import Foundation
import Observation
import WatchConnectivity

@MainActor @Observable final class WatchLibrary: NSObject, WCSessionDelegate {
  private(set) var edition: WatchEdition?
  private(set) var pending: [String: WatchRead] = [:]
  private(set) var available = Set<String>()
  private(set) var received = Date.distantPast
  private(set) var error: String?
  private let root: URL = {
    #if DEBUG
    if ProcessInfo.processInfo.arguments.contains("--watch-ui-test") {
      return URL.applicationSupportDirectory.appending(path: "WatchLibraryUITest")
    }
    #endif
    return URL.applicationSupportDirectory.appending(path: "WatchLibrary")
  }()
  private var editionURL: URL { root.appending(path: "edition.json") }
  private var readsURL: URL { root.appending(path: "reads.json") }
  private var mediaFolder: URL { root.appending(path: "Media") }
  private var sendTask: Task<Void, Never>?
  private var requested = Set<String>()

  override init() {
    super.init()
    do {
      try FileManager.default.createDirectory(at: mediaFolder, withIntermediateDirectories: true)
      if let data = try? Data(contentsOf: editionURL) {
        let cached = try JSONDecoder().decode(CachedEdition.self, from: data)
        edition = cached.edition
        received = cached.received
      }
      if let data = try? Data(contentsOf: readsURL) { pending = try JSONDecoder().decode([String: WatchRead].self, from: data) }
      available = Set(try FileManager.default.contentsOfDirectory(atPath: mediaFolder.path))
    } catch { self.error = error.localizedDescription }
    rebuildReadIndex()
    #if DEBUG
    if ProcessInfo.processInfo.arguments.contains("--watch-ui-test") {
      installTestEdition()
      return
    }
    #endif
    WCSession.default.delegate = self
    WCSession.default.activate()
  }
  private struct CachedEdition: Codable {
    let edition: WatchEdition
    let received: Date
  }
  private(set) var read = Set<String>()
  private func rebuildReadIndex() {
    read = Set(edition?.read ?? []).union(pending.values.filter { $0.scope == edition?.scope }.map(\.id))
  }
  func mark(_ stories: [WatchHeadline]) {
    guard let scope = edition?.scope else { return }
    var next = pending
    for story in stories where !read.contains(story.id) {
      next[story.id] = WatchRead(scope: scope, id: story.id, title: story.title, source: story.source)
    }
    guard next.count != pending.count else { return }
    do {
      try saveReads(next)
      if sendTask == nil {
        sendTask = Task {
          try? await Task.sleep(for: .milliseconds(350))
          sendReads()
          sendTask = nil
        }
      }
    } catch { self.error = error.localizedDescription }
  }
  private func saveReads(_ next: [String: WatchRead]) throws {
    try JSONEncoder().encode(next).write(to: readsURL, options: .atomic)
    pending = next
    rebuildReadIndex()
  }
  private func sendReads() {
    guard WCSession.default.activationState == .activated else { return }
    let queued = WCSession.default.outstandingUserInfoTransfers.compactMap { $0.userInfo["read"] as? Data }
      .flatMap { (try? JSONDecoder().decode([WatchRead].self, from: $0)) ?? [] }
    let sent = Set(queued.filter { $0.scope == edition?.scope }.map(\.id))
    let remaining = pending.values.filter { !sent.contains($0.id) && $0.scope == edition?.scope }
    var batch: [WatchRead] = []
    for read in remaining {
      batch.append(read)
      if batch.count == 16 { transferReads(batch); batch.removeAll() }
    }
    if !batch.isEmpty { transferReads(batch) }
  }
  private func transferReads(_ reads: [WatchRead]) {
    if let data = try? JSONEncoder().encode(reads) { WCSession.default.transferUserInfo(["read": data]) }
  }
  func refresh() {
    guard WCSession.default.activationState == .activated else { return }
    if !WCSession.default.outstandingUserInfoTransfers.contains(where: { $0.userInfo["refresh"] != nil }) {
      WCSession.default.transferUserInfo(["refresh": true])
    }
    requested.removeAll()
    sendReads()
    requestMedia()
  }
  private func requestMedia() {
    guard let edition, WCSession.default.activationState == .activated else { return }
    let keys = Set(edition.stories.values.compactMap(\.media)).subtracting(available)
    requested.formIntersection(keys)
    let batch = Array(keys.subtracting(requested).prefix(max(0, 12 - requested.count)))
    if !batch.isEmpty {
      requested.formUnion(batch)
      WCSession.default.transferUserInfo(["scope": edition.scope, "media": batch])
    }
  }
  func mediaURL(_ story: WatchHeadline) -> URL? {
    guard let key = story.media, available.contains(key) else { return nil }
    return mediaFolder.appending(path: key)
  }
  private func accept(_ url: URL, metadata: [String: Any]) {
    defer { try? FileManager.default.removeItem(at: url) }
    do {
      if let stamp = metadata["edition"] as? Double {
        let date = Date(timeIntervalSince1970: stamp)
        guard date > received else { return }
        let next = try JSONDecoder().decode(WatchEdition.self, from: Data(contentsOf: url))
        try JSONEncoder().encode(CachedEdition(edition: next, received: date)).write(to: editionURL, options: .atomic)
        let acknowledged = Set(next.read)
        edition = next
        try saveReads(pending.filter { $0.value.scope == next.scope && !acknowledged.contains($0.key) })
        received = date
        let keep = Set(next.stories.values.compactMap(\.media))
        for key in available.subtracting(keep) {
          try? FileManager.default.removeItem(at: mediaFolder.appending(path: key))
          available.remove(key)
        }
      } else if let key = metadata["media"] as? String, metadata["scope"] as? String == edition?.scope,
                key.count == 64, key.allSatisfy(\.isHexDigit),
                edition?.stories.values.contains(where: { $0.media == key }) == true {
        if !available.contains(key) {
          try FileManager.default.moveItem(at: url, to: mediaFolder.appending(path: key))
          available.insert(key)
        }
      }
      error = nil
      requestMedia()
    } catch { self.error = error.localizedDescription }
  }
  nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
    // WCSession removes the incoming file as soon as this callback returns.
    let copy = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    do {
      try FileManager.default.moveItem(at: file.fileURL, to: copy)
      let metadata = file.metadata ?? [:]
      Task { @MainActor in accept(copy, metadata: metadata) }
    } catch { Task { @MainActor in self.error = error.localizedDescription } }
  }
  func finishBackgroundDelivery() async {
    let session = WCSession.default
    while session.activationState != .activated || session.hasContentPending {
      do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
    }
    await Task.yield()
    sendReads()
  }
  nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
    if state == .activated {
      Task { @MainActor in
        if edition == nil { refresh() }
        else { sendReads(); requestMedia() }
      }
    }
  }
}

#if DEBUG
private extension WatchLibrary {
  func installTestEdition() {
    let env = ProcessInfo.processInfo.environment
    guard let editionJSON = env["WATCH_EDITION"] else { return }
    do {
      if env["WATCH_KEEP_READS"] == nil { try saveReads([:]) }
      let incoming = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
      try Data(editionJSON.utf8).write(to: incoming)
      accept(incoming, metadata: ["edition": Date.now.timeIntervalSince1970])
      if let media = env["WATCH_MEDIA"], let edition, let key = edition.stories.values.compactMap(\.media).first {
        try Data(media.utf8).write(to: incoming)
        accept(incoming, metadata: ["media": key, "scope": edition.scope])
      }
    } catch { self.error = error.localizedDescription }
  }
}
#endif
