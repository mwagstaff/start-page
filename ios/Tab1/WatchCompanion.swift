import Foundation
import WatchConnectivity

@MainActor final class WatchCompanion: NSObject, WCSessionDelegate {
  static let shared = WatchCompanion()
  private var store: LibraryStore { LibraryStore.shared }
  private var work: Task<Void, Never>?
  private var dirty = false
  private var lastData: Data?
  private var media: [String: MediaSource] = [:]
  private var scope: String {
    let account = UserDefaults.standard.string(forKey: "tab1.activeAccount")
    let pairing = UserDefaults.standard.string(forKey: "tab1.watchPairing") ?? ""
    return fileID([store.server, store.root.lastPathComponent, account ?? pairing].joined(separator: "\n"))
  }
  func start() {
    guard WCSession.isSupported() else { return }
    WCSession.default.delegate = self
    WCSession.default.activate()
  }
  func changed() {
    guard WCSession.isSupported(), WCSession.default.activationState == .activated,
          WCSession.default.isWatchAppInstalled else { return }
    dirty = true
    guard work == nil else { return }
    work = Task {
      while dirty {
        dirty = false
        try? await Task.sleep(for: .seconds(1))
        await publish()
      }
      work = nil
    }
  }
  private func publish() async {
    await store.load()
    guard !store.switchingLibrary else { dirty = true; return }
    let identity = scope
    let outstanding = WCSession.default.outstandingFileTransfers
    for transfer in outstanding where transfer.file.metadata?["scope"] as? String != identity {
      transfer.cancel()
    }
    // An offline watch needs only one queued edition. Completion publishes the newest state.
    guard !outstanding.contains(where: { $0.file.metadata?["edition"] != nil && $0.file.metadata?["scope"] as? String == identity }) || media.isEmpty else { return }
    let library = store.library.snapshot, root = store.root
    let defaults = UserDefaults.standard
    let show = defaults.bool(forKey: "showReadStories"), scroll = defaults.object(forKey: "readWhenPassed") as? Bool ?? true
    do {
      let (snapshot, data) = try await Task.detached(priority: .utility) {
        let snapshot = PhoneEdition(library: library, root: root, scope: identity, showRead: show, scroll: scroll)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (snapshot, try encoder.encode(snapshot.edition))
      }.value
      guard scope == identity, !store.switchingLibrary else { return }
      media = snapshot.media
      guard data != lastData,
            !WCSession.default.outstandingFileTransfers.contains(where: { $0.file.metadata?["edition"] != nil }) else { return }
      try send(data, metadata: ["edition": Date.now.timeIntervalSince1970, "scope": identity])
      lastData = data
    } catch { homeLog.error("Watch edition transfer failed: \(error.localizedDescription)") }
  }
  private func send(_ data: Data, metadata: [String: Any]) throws {
    let url = FileManager.default.temporaryDirectory.appending(path: "tab1-watch-" + UUID().uuidString)
    try data.write(to: url, options: .atomic)
    WCSession.default.transferFile(url, metadata: metadata)
  }
  private func receive(_ info: [String: Any]) async {
    await store.load()
    guard !store.switchingLibrary else { return }
    if let data = info["read"] as? Data, let reads = try? JSONDecoder().decode([WatchRead].self, from: data) {
      store.applyWatchReads(reads.filter { $0.scope == scope })
      changed()
    }
    if info["refresh"] != nil { lastData = nil; changed() }
    if let keys = info["media"] as? [String], info["scope"] as? String == scope {
      if media.isEmpty { await publish() }
      let identity = scope
      for key in keys {
        guard scope == identity, !store.switchingLibrary else { break }
        guard let source = media[key],
              !WCSession.default.outstandingFileTransfers.contains(where: { $0.file.metadata?["media"] as? String == key }) else { continue }
        do {
          let data = try await Task.detached(priority: .utility) { try source.encode() }.value
          guard scope == identity, !store.switchingLibrary else { break }
          try send(data, metadata: ["media": key, "scope": identity])
        } catch { homeLog.error("Watch media transfer failed: \(error.localizedDescription)") }
      }
    }
  }
  nonisolated func session(_ session: WCSession, didReceiveUserInfo info: [String: Any]) {
    Task { await receive(info) }
  }
  nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
    Task { @MainActor in changed() }
  }
  nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
    Task { @MainActor in lastData = nil; changed() }
  }
  nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
  nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
  nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
    try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
    if fileTransfer.file.metadata?["edition"] != nil {
      Task { @MainActor in
        if error != nil { lastData = nil }
        changed()
      }
    }
  }
}
