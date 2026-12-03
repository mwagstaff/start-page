import SwiftUI
import ImageIO

@main struct Tab1WatchApp: App {
  @State private var library = WatchLibrary()
  var body: some Scene {
    WindowGroup { WatchHome().environment(library) }
      .backgroundTask(.watchConnectivity) { await library.finishBackgroundDelivery() }
  }
}

private enum WatchRoute: Hashable {
  case detail(String), article(String)
}

private struct WatchHome: View {
  @Environment(WatchLibrary.self) private var library
  @Environment(\.scenePhase) private var phase
  @State private var path: [WatchRoute] = []
  @State private var hidden = Set<String>()
  @State private var expanded: [String: Int] = [:]
  @State private var tracking = WatchScroll()
  private func visit() {
    hidden = library.edition?.showRead == true ? [] : library.read
  }
  var body: some View {
    NavigationStack(path: $path) {
      feed
        .navigationDestination(for: WatchRoute.self) { route in
          switch route {
          case .detail(let id): WatchDetail(id: id, full: false)
          case .article(let id): WatchDetail(id: id, full: true)
          }
        }
    }
    .onChange(of: library.edition?.scope, initial: true) { old, new in
      if old != new { path = []; expanded = [:] }
      visit()
    }
    .onChange(of: library.edition?.showRead) { visit() }
    .onChange(of: path) { tracking.reset() }
    .onChange(of: phase) { _, phase in
      tracking.reset()
      if phase == .background { visit() }
      if phase == .active { library.refresh() }
    }
  }
  private var feed: some View {
    let edition = library.edition
    let sections = (edition?.sections(excluding: hidden) ?? []).map { section in
      let count = expanded[section.group.id, default: 0]
      return (group: section.group, ids: section.latest + section.more.prefix(count), more: section.more.count > count)
    }
    let order = sections.flatMap { $0.ids }
    return List {
      if let edition {
        ForEach(sections, id: \.group.id) { section in
          if !section.ids.isEmpty || section.more {
            Section {
              ForEach(section.ids, id: \.self) { id in
                if let story = edition.stories[id] {
                  WatchRow(story: story, read: library.read.contains(id))
                    .padding(.vertical, 5)
                    .listRowInsets(EdgeInsets(top: 0, leading: 7, bottom: 0, trailing: 7))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("watch-feed")) } action: { frame in
                      guard edition.readWhenPassed, phase == .active,
                            path.isEmpty else { return }
                      let ids = tracking.update(id, frame: frame, order: order)
                      if !ids.isEmpty { library.mark(ids.compactMap { edition.stories[$0] }) }
                    }
                }
              }
              if section.more {
                Button("More stories") { expanded[section.group.id, default: 0] += max(1, min(100, edition.moreStoriesCount ?? 20)) }
              }
            } header: {
              Text(section.group.title)
            }
          }
        }
        if sections.allSatisfy({ $0.ids.isEmpty && !$0.more }) {
          Text("You’re caught up")
        }
        Text("Synced \(library.received, style: .relative) ago").font(.footnote).foregroundStyle(.secondary)
      } else {
        Text("Open Tab1 on your iPhone to sync your stories.")
      }
      if let error = library.error { Text(error).font(.footnote) }
      Button("Refresh", systemImage: "arrow.clockwise") { visit(); library.refresh() }
    }
    .coordinateSpace(name: "watch-feed")
    .onChange(of: library.received) { tracking.reset() }
    .navigationTitle("Stories")
  }
}

// Keep the previous full-row bottom, so a partial exit or an upward scroll never counts.
private final class WatchScroll {
  private var frames: [String: CGRect] = [:]
  private var passed = Set<String>()
  func update(_ id: String, frame: CGRect, order: [String]) -> [String] {
    guard let previous = frames.updateValue(frame, forKey: id),
          frame.minY < previous.minY, frame.minY <= 0,
          let index = order.firstIndex(of: id) else { return [] }
    // List may recycle a row before its final frame arrives. Once the next row's
    // leading edge crosses the viewport, every preceding row has fully exited.
    let end = frame.maxY <= 0 ? index + 1 : index
    return order[..<end].filter { passed.insert($0).inserted }
  }
  func reset() { frames.removeAll(); passed.removeAll() }
}

private struct WatchRow: View {
  @Environment(WatchLibrary.self) private var library
  @Environment(\.dynamicTypeSize) private var size
  let story: WatchHeadline
  let read: Bool
  var body: some View {
    NavigationLink(value: WatchRoute.detail(story.id)) {
      HStack {
        VStack(alignment: .leading, spacing: 3) {
          Text(story.title).font(.headline).fixedSize(horizontal: false, vertical: true)
          Text(story.source).font(.caption2)
          if let date = story.published { Text(date, style: .relative).font(.caption2) }
        }
        if !size.isAccessibilitySize, story.hasImage, let url = library.mediaURL(story) {
          WatchPicture(url: url, side: 36)
        }
        if read { Image(systemName: "checkmark").font(.caption2) }
      }.foregroundStyle(read ? .secondary : .primary)
    }
    .accessibilityIdentifier(story.id)
    .accessibilityValue(read ? "Read" : "Unread")
    .swipeActions {
      if !read { Button("Mark as read", systemImage: "checkmark") { library.mark([story]) }.tint(.indigo) }
    }
    .accessibilityAction(named: "Mark as read") { library.mark([story]) }
  }
}

private func loadMedia(_ url: URL?) async -> WatchMedia? {
  guard let url else { return nil }
  return await Task.detached(priority: .utility) {
    try? JSONDecoder().decode(WatchMedia.self, from: Data(contentsOf: url))
  }.value
}

private struct WatchPicture: View {
  let url: URL
  let side: CGFloat
  @State private var image: CGImage?
  var body: some View {
    ZStack {
      if let image {
        Image(decorative: image, scale: 2).resizable().scaledToFill()
          .frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: 5))
      }
    }.task(id: url) {
      let media = await loadMedia(url)
      guard !Task.isCancelled else { return }
      image = media?.image.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
  }
}

private struct WatchDetail: View {
  @Environment(WatchLibrary.self) private var library
  let id: String
  let full: Bool
  @State private var article: String?
  var body: some View {
    ScrollView {
      if let story = library.edition?.stories[id] {
        VStack(alignment: .leading, spacing: 8) {
          Text(story.title).font(.headline)
          Text(story.source).font(.caption)
          if let date = story.published { Text(date.formatted()).font(.caption2) }
          if full { Text(article ?? "") }
          else {
            if story.hasImage, let url = library.mediaURL(story) {
              WatchPicture(url: url, side: 100)
            }
            Text(story.detail)
            if let article, !article.isEmpty {
              NavigationLink("Read full article", value: WatchRoute.article(id))
            }
            Button(library.read.contains(id) ? "Read" : "Mark as read", systemImage: "checkmark") { library.mark([story]) }
              .disabled(library.read.contains(id))
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { library.mark([story]) }
        .task(id: library.mediaURL(story)) {
          let media = await loadMedia(library.mediaURL(story))
          if !Task.isCancelled { article = media?.article }
        }
      }
    }.navigationTitle(full ? "Article" : "Story")
  }
}
