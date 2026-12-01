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
  case groups, group(String), detail(String), article(String)
}

private struct WatchHome: View {
  @Environment(WatchLibrary.self) private var library
  @Environment(\.scenePhase) private var phase
  @State private var path: [WatchRoute] = []
  @State private var hidden = Set<String>()
  @State private var overflowHidden = Set<String>()
  @State private var tracking = WatchScroll()
  private func visit() {
    overflowHidden = library.edition?.showRead == true ? [] : library.read
    if path.isEmpty { hidden = overflowHidden }
  }
  var body: some View {
    NavigationStack(path: $path) {
      feed(groupID: nil)
        .navigationDestination(for: WatchRoute.self) { route in
          switch route {
          case .groups:
            List {
              if let edition = library.edition {
                let sections = edition.sections(excluding: hidden).filter { !$0.more.allSatisfy(overflowHidden.contains) }
                if sections.isEmpty { Text("You’re caught up") }
                ForEach(sections, id: \.group.id) { section in
                  NavigationLink(section.group.title, value: WatchRoute.group(section.group.id))
                }
              }
            }.navigationTitle("All stories")
          case .group(let id): feed(groupID: id)
          case .detail(let id): WatchDetail(id: id, full: false)
          case .article(let id): WatchDetail(id: id, full: true)
          }
        }
    }
    .onChange(of: library.edition?.scope, initial: true) { old, new in
      if old != new { path = [] }
      visit()
    }
    .onChange(of: library.edition?.showRead) { visit() }
    .onChange(of: path) { old, new in
      tracking.reset()
      let wasArchive = old.first == .groups || isGroup(old.first)
      let nowArchive = new.first == .groups || isGroup(new.first)
      if wasArchive != nowArchive { visit() }
    }
    .onChange(of: phase) { _, phase in
      tracking.reset()
      if phase == .background { visit() }
      if phase == .active { library.refresh() }
    }
  }
  private func isGroup(_ route: WatchRoute?) -> Bool {
    if case .group = route { return true }; return false
  }
  private func feed(groupID: String?) -> some View {
    let edition = library.edition
    let sections = edition?.sections(excluding: hidden) ?? []
    let title = groupID.flatMap { id in sections.first { $0.group.id == id }?.group.title } ?? "Latest"
    let order = sections.flatMap { section -> [String] in
      if let groupID {
        return section.group.id == groupID ? section.more.filter { !overflowHidden.contains($0) } : []
      }
      return section.latest
    }
    return List {
      if let edition {
        if groupID == nil { NavigationLink("All stories", value: WatchRoute.groups) }
        ForEach(sections, id: \.group.id) { section in
          if groupID == nil || groupID == section.group.id {
            let ids = groupID == nil ? section.latest : section.more.filter { !overflowHidden.contains($0) }
            let more = groupID == nil && !section.more.allSatisfy(overflowHidden.contains)
            if !ids.isEmpty || more {
              Section {
                ForEach(ids, id: \.self) { id in
                  if let story = edition.stories[id] {
                    WatchRow(story: story, read: library.read.contains(id))
                      .padding(.vertical, 5)
                      .listRowInsets(EdgeInsets(top: 0, leading: 7, bottom: 0, trailing: 7))
                      .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("watch-feed-" + title)) } action: { frame in
                        guard edition.readWhenPassed, phase == .active,
                              groupID.map({ path.last == .group($0) }) ?? path.isEmpty else { return }
                        let ids = tracking.update(id, frame: frame, order: order)
                        if !ids.isEmpty { library.mark(ids.compactMap { edition.stories[$0] }) }
                      }
                  }
                }
                if more { NavigationLink("More stories", value: WatchRoute.group(section.group.id)) }
              } header: {
                if groupID == nil { Text(section.group.title) }
              }
            }
          }
        }
        if sections.allSatisfy({ groupID == nil ? $0.latest.isEmpty : $0.group.id != groupID || $0.more.allSatisfy(overflowHidden.contains) }) {
          Text("You’re caught up")
        }
        Text("Synced \(library.received, style: .relative) ago").font(.footnote).foregroundStyle(.secondary)
      } else {
        Text("Open tab1 on your iPhone to sync your stories.")
      }
      if let error = library.error { Text(error).font(.footnote) }
      Button("Refresh", systemImage: "arrow.clockwise") { visit(); library.refresh() }
    }
    .coordinateSpace(name: "watch-feed-" + title)
    .onChange(of: library.received) { tracking.reset() }
    .navigationTitle(title)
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
