import UIKit

// Separate hourly files let a large batch retain one event per article without
// rewriting the preferences flight recorder for every delegate callback.
final class ArticleTimingLog: @unchecked Sendable {
  static let shared = ArticleTimingLog()
  private let queue = DispatchQueue(label: "tab1.article-timing")
  private let root = URL.cachesDirectory.appending(path: "ArticleTiming", directoryHint: .isDirectory)
  private var openHour: Int?
  private var handle: FileHandle?

  func append(_ line: String, at date: Date) {
    queue.async { self.write(line, at: date) }
  }

  private func write(_ line: String, at date: Date) {
    let hour = Int(Date.now.timeIntervalSince1970 / 3600)
    do {
      if hour != openHour {
        try handle?.close()
        handle = nil
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
          if let old = Int(file.lastPathComponent), old < hour - 47 { try? FileManager.default.removeItem(at: file) }
        }
        let url = root.appending(path: String(hour))
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
        handle = try FileHandle(forWritingTo: url)
        try handle?.seekToEnd()
        openHour = hour
      }
      try handle?.write(contentsOf: Data("\(date.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))) \(line)\n".utf8))
    } catch {
      openHour = nil
      NSLog("Article timing log unavailable: %ld", (error as NSError).code)
    }
  }

  func report() -> String {
    queue.sync {
      let hour = Int(Date.now.timeIntervalSince1970 / 3600)
      return ((hour - 47)...hour).compactMap {
        try? String(contentsOf: root.appending(path: String($0)), encoding: .utf8)
      }.joined()
    }
  }
}

final class ArticleHandoff: @unchecked Sendable {
  let key: String
  let at: Date

  private let lock = NSLock()
  private var saved = false

  let directory: URL?
  var confirmed: Bool { lock.withLock { saved } }

  init(key: String, at: Date, directory: URL? = nil) {
    self.key = key
    self.at = at
    self.directory = directory
  }

  func confirmSave(at date: Date) {
    // Coalesced snapshots can contain the same installed article.
    let firstSave = lock.withLock {
      guard !saved else { return false }
      saved = true
      return true
    }
    guard firstSave else { return }
    if let directory { try? FileManager.default.removeItem(at: directory) }
    let delay = Int(date.timeIntervalSince(at) * 1000)
    ArticleTimingLog.shared.append("Article saved to offline library " + key + " handoffToSaveMs=\(delay)", at: date)
  }

  static func key(_ descriptor: DownloadDescriptor, task: Int) -> String {
    "story=\(fileID(descriptor.story).prefix(16)) task=\(task) attempt=\((descriptor.retryAttempt ?? 0) + 1)"
  }
}

/// A bounded, local flight recorder. Keep each hour separately so morning activity
/// cannot displace the preceding night's evidence. All callers supply metadata only.
@MainActor final class DownloadDiagnostics {
  static let shared = DownloadDiagnostics()
  private lazy var recorder = DiagnosticRecorder(queue: queue)
  private let queue = DispatchQueue(label: "tab1.download-diagnostics", qos: .utility)
  enum Evidence: String { case wake, push, receipt, discovery, firstAttempt }
  private var state: String {
    switch UIApplication.shared.applicationState {
    case .active: return "active"
    case .background: return "background"
    default: return "inactive"
    }
  }

  func event(_ message: String, retaining evidence: Evidence? = nil) {
    let state = state, date = Date.now
    queue.async { [recorder] in recorder.event(message, state: state, date: date, retaining: evidence) }
  }

  private var lastActivation: Date?

  func activated() {
    lastActivation = .now
    conditions("Entered foreground")
  }

  func networkTiming(kind: String, attempt: Int, queued: Date?, start: Date?, end: Date?, callback: Date) {
    let state = state, activation = lastActivation
    queue.async { [recorder] in
      recorder.networkTiming(kind: kind, attempt: attempt, queued: queued, start: start, end: end,
                             callback: callback, state: state, activation: activation)
    }
  }

  func conditions(_ message: String) {
    let availability: String
    switch UIApplication.shared.backgroundRefreshStatus {
    case .available: availability = "available"
    case .denied: availability = "denied"
    default: availability = "restricted or unknown"
    }
    event("\(message). Background App Refresh=\(availability), low power=\(ProcessInfo.processInfo.isLowPowerModeEnabled), protected data available=\(UIApplication.shared.isProtectedDataAvailable)", retaining: .wake)
  }

  func transfer(_ kind: String, _ outcome: String) {
    let state = state
    queue.async { [recorder] in recorder.transfer(kind, outcome, state: state) }
  }

  func flush() async {
    await withCheckedContinuation { done in
      queue.async { [recorder] in recorder.flush(); done.resume() }
    }
  }

  func report() async -> String {
    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    let header = "tab1 \(version) (\(build)) · iOS \(UIDevice.current.systemVersion)"
    return await withCheckedContinuation { done in
      queue.async { [recorder] in done.resume(returning: recorder.report(header: header)) }
    }
  }
}

// Confined to the recorder queue, including delayed writes. Resuming a backlog
// must never make a tap wait for preference serialization or log-file reads.
private final class DiagnosticRecorder: @unchecked Sendable {
  private let queue: DispatchQueue
  init(queue: DispatchQueue) { self.queue = queue }
  private let defaults: UserDefaults = {
    let process = ProcessInfo.processInfo
    if process.arguments.contains("--ui-testing"), let suite = process.environment["TAB1_TEST_DIAGNOSTICS_SUITE"] {
      return UserDefaults(suiteName: suite) ?? .standard
    }
    return .standard
  }()
  private let prefix = "tab1.downloadDiagnostics.v1."
  private var hour = -1
  private var lines: [String] = []
  private var categories: [String] = []
  private var omitted = 0
  private var totals: [String: Int] = [:]
  private var pending: DispatchWorkItem?

  private func selectHour() {
    let current = Int(Date.now.timeIntervalSince1970 / 3600)
    guard current != hour else { return }
    if hour >= 0 { flush() }
    hour = current
    let key = prefix + String(hour)
    let saved = defaults.dictionary(forKey: key)
    omitted = saved?["omitted"] as? Int ?? 0
    lines = saved?["events"] as? [String] ?? []
    categories = saved?["categories"] as? [String] ?? []
    if categories.count != lines.count { categories = Array(repeating: "", count: lines.count) }
    totals = saved?["transfers"] as? [String: Int] ?? [:]
    for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
      if let stored = Int(key.dropFirst(prefix.count)), stored < hour - 47 {
        defaults.removeObject(forKey: key)
      }
    }
  }

  func event(_ message: String, state: String, date: Date, retaining evidence: DownloadDiagnostics.Evidence? = nil) {
    selectHour()
    // Preserve the earliest and latest evidence in each channel independently.
    // Retry chatter and individual saves cannot evict wake or receipt evidence.
    let category = evidence?.rawValue ?? ""
    let matching = categories.indices.filter { categories[$0] == category }
    if matching.count >= (evidence == nil ? 100 : 64) {
      let index = matching[evidence == nil ? 20 : 8]
      lines.remove(at: index)
      categories.remove(at: index)
      omitted += 1
    }
    categories.append(category)
    lines.append("\(date.ISO8601Format()) [\(state)] \(message)")
    flush()
  }

  func networkTiming(kind: String, attempt: Int, queued: Date?, start: Date?, end: Date?, callback: Date, state: String, activation: Date?) {
    let timing: String
    if let start, let end, let activation, activation <= callback, state == "active" {
      if end < activation { timing = "finished before activation" }
      else if start < activation { timing = "spanned activation" }
      else { timing = "started after activation" }
    } else {
      timing = end == nil ? "response end unavailable" : "recorded"
    }
    let firstArticle = kind == "article" && attempt == 1
    var handoff = ""
    if firstArticle, let queued, let activation, activation <= callback, state == "active" {
      handoff = queued < activation ? ", queued before activation" : ", queued after activation"
    }
    let outcome = "attempt \(attempt) network timing: \(timing)\(handoff)"
    selectHour()
    if totals["\(state) · \(kind) · \(outcome)"] == nil {
      event("\(kind) attempt \(attempt) timing sample: queued=\(queued?.ISO8601Format() ?? "unknown"), request=\(start?.ISO8601Format() ?? "unknown"), last byte=\(end?.ISO8601Format() ?? "unknown"), metrics callback=\(callback.ISO8601Format())", state: state, date: callback, retaining: firstArticle ? .firstAttempt : nil)
    }
    transfer(kind, outcome, state: state)
  }

  func transfer(_ kind: String, _ outcome: String, state: String) {
    selectHour()
    let key = "\(state) · \(kind) · \(outcome)"
    totals[key, default: 0] += 1
    if totals[key] == 1 { flush() }
    else if pending == nil {
      let write = DispatchWorkItem { [weak self] in self?.flush() }
      pending = write
      queue.asyncAfter(deadline: .now() + 15, execute: write)
    }
  }

  func flush() {
    pending?.cancel()
    pending = nil
    guard hour >= 0 else { return }
    defaults.set(["events": lines, "categories": categories, "transfers": totals, "omitted": omitted], forKey: prefix + String(hour))
  }

  func report(header: String) -> String {
    selectHour()
    flush()
    var result = [header, "Background downloads · UTC · last 48 hourly periods"]
    for bucket in (hour - 47)...hour {
      guard let data = defaults.dictionary(forKey: prefix + String(bucket)) else { continue }
      result.append("\n" + Date(timeIntervalSince1970: Double(bucket) * 3600).ISO8601Format())
      if let omitted = data["omitted"] as? Int, omitted > 0 {
        result.append("Intermediate events omitted in this hour: \(omitted)")
      }
      result += data["events"] as? [String] ?? []
      let counts = data["transfers"] as? [String: Int] ?? [:]
      result += counts.keys.sorted().map { "\($0): \(counts[$0] ?? 0)" }
    }
    result.append("\nArticle file handoffs and offline library writes · UTC\n" + ArticleTimingLog.shared.report())
    return result.joined(separator: "\n")
  }
}
