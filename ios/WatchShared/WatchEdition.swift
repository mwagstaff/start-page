import Foundation

struct WatchHeadline: Codable, Identifiable {
  let id: String
  let title: String
  let source: String
  let published: Date?
  let detail: String
  let media: String?
  var hasImage = false
}

struct WatchGroup: Codable, Identifiable {
  let id: String
  let title: String
  var candidates: [String]
  let limit: Int
  var archive: [String]
}

struct WatchEdition: Codable {
  var moreStoriesCount: Int? = nil
  let scope: String
  let updated: Date?
  let showRead: Bool
  let readWhenPassed: Bool
  let groups: [WatchGroup]
  let stories: [String: WatchHeadline]
  let read: [String]

  // Reserve Latest slots first, including while browsing the overflow offline.
  func sections(excluding hidden: Set<String>) -> [(group: WatchGroup, latest: [String], more: [String])] {
    var allocated = Set<String>()
    let latest = groups.map { group in
      var ids: [String] = []
      for id in group.candidates where ids.count < group.limit && !hidden.contains(id) {
        if allocated.insert(id).inserted { ids.append(id) }
      }
      return ids
    }
    return groups.enumerated().map { index, group in
      (group, latest[index], group.archive.filter { !hidden.contains($0) && !allocated.contains($0) })
    }
  }
}

struct WatchMedia: Codable {
  let article: String?
  let image: Data?
}

struct WatchRead: Codable {
  let scope: String
  let id: String
  let title: String
  let source: String
}
