import Foundation
import ImageIO
import UniformTypeIdentifiers

struct MediaSource {
  let article: Article?
  let image: URL?

  func encode() throws -> Data {
    var thumbnail: Data?
    if let image, let source = CGImageSourceCreateWithURL(image as CFURL, nil),
       let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 384
       ] as CFDictionary) {
      let data = NSMutableData()
      if let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(target, scaled, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        if CGImageDestinationFinalize(target) { thumbnail = data as Data }
      }
    }
    return try JSONEncoder().encode(WatchMedia(article: article.map { htmlText($0.html) }, image: thumbnail))
  }
}

struct PhoneEdition {
  let edition: WatchEdition
  let media: [String: MediaSource]

  init(library: Library, root: URL, scope: String, showRead: Bool, scroll: Bool) {
    let pictures = library.settings["profile"]["pictures"] != .bool(false)
    let settings = library.settings["tabs"]["home"]["cards"].array
    var groups = library.cards.map { card in
      let configured = settings.first { $0["id"].string == card.id }?["limit"].number
      let limit = configured.flatMap { Int(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil }
      return WatchGroup(id: card.id, title: card.title, candidates: card.items.map(\.id),
                        limit: limit ?? 8, archive: [])
    }
    let byTitle = Dictionary(groups.map { ($0.title.lowercased(), $0.id) }, uniquingKeysWith: { _, last in last })
    var archive: [String: [String]] = [:]
    var unknown: [String: String] = [:]
    let known = Set(groups.map(\.id))
    var stories: [String: WatchHeadline] = [:]
    var sources: [String: MediaSource] = [:]
    func add(_ story: Story, entry: Entry?) {
      let image = pictures ? story.image.flatMap { entry?.assets[$0] } : nil
      let article = entry?.article
      var key: String?
      if article != nil || image != nil {
        let version = fileID([scope, story.id, article?.downloadedAt ?? "", image ?? ""].joined(separator: "\n"))
        sources[version] = MediaSource(article: article, image: image.map { root.appending(path: $0) })
        key = version
      }
      let summary = story.summary
      let text = ([summary?.recap].compactMap { $0 } + (summary?.discussion?.bullets ?? [])).filter { !$0.isEmpty }
      stories[story.id] = WatchHeadline(id: story.id, title: story.title,
        source: story.source ?? URL(string: story.link)?.host ?? "", published: story.published,
        detail: text.isEmpty ? htmlText(story.excerpt ?? "") : text.joined(separator: "\n\n"), media: key, hasImage: image != nil)
    }
    for entry in library.entries.values {
      add(entry.story, entry: entry)
      let group = entry.feedGroup ?? FeedGroup(source: entry.story)
      let id = group.id.hasPrefix("source:") ? byTitle[group.title.lowercased()] ?? group.id : group.id
      archive[id, default: []].append(entry.id)
      if !known.contains(id) { unknown[id] = group.title }
    }
    for card in library.cards {
      for story in card.items where stories[story.id] == nil { add(story, entry: nil) }
    }
    for (id, title) in unknown.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) }) {
      groups.append(WatchGroup(id: id, title: title, candidates: [], limit: 0, archive: []))
    }
    let dates = library.entries.mapValues { $0.story.published ?? $0.collected }
    for i in groups.indices {
      groups[i].archive = (archive[groups[i].id] ?? []).sorted {
        let a = dates[$0] ?? .distantPast, b = dates[$1] ?? .distantPast
        return a == b ? $0 < $1 : a > b
      }
    }
    edition = WatchEdition(moreStoriesCount: UserDefaults.standard.object(forKey: "moreStoriesCount") as? Int ?? 20, scope: scope, updated: library.updated, showRead: showRead,
      readWhenPassed: scroll, groups: groups, stories: stories,
      read: library.reading.compactMap { $0.value.read ? $0.key : nil }.sorted())
    media = sources
  }
}
