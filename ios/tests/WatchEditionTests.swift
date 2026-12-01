import Foundation
import ImageIO

@main struct WatchEditionTests {
  static func main() throws {
    var library = Library()
    let news = (0..<4).map { Story(title: "Headline \($0)", link: "https://example.com/\($0)", source: "News") }
    let card = Card(id: "app-news", title: "News", items: Array(news.prefix(3)))
    library.cards = [card]
    library.settings["tabs"]["home"]["cards"] = .array([.object(["id": .string(card.id), "limit": .number(1)])])
    for (index, story) in news.enumerated() {
      library.entries[story.id] = Entry(story: story, collected: Date(timeIntervalSince1970: Double(index)))
    }
    library.reading[news[0].id] = Reading(read: true)
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let imagePath = "ios/Tab1/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
    library.entries[news[1].id]?.story.image = "image"
    library.entries[news[1].id]?.assets["image"] = imagePath
    library.entries[news[1].id]?.article = Article(title: "Example", html: "<p>One &amp; two</p>", images: [], downloadedAt: "today")
    func make() -> PhoneEdition {
      PhoneEdition(library: library, root: root, scope: "sample", showRead: false, scroll: true)
    }
    let transfer = make()
    let edition = try JSONDecoder().decode(WatchEdition.self, from: JSONEncoder().encode(transfer.edition))
    let section = edition.sections(excluding: Set(edition.read))[0]
    precondition(section.group.id == "app-news" && section.latest == [news[1].id])
    precondition(section.more == [news[3].id, news[2].id])
    let source = transfer.media[edition.stories[news[1].id]!.media!]!
    let media = try JSONDecoder().decode(WatchMedia.self, from: source.encode())
    precondition(media.article?.trimmingCharacters(in: .whitespacesAndNewlines) == "One & two")
    let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(media.image! as CFData, nil)!, 0, nil)!
    precondition(max(image.width, image.height) == 384)
    library.settings["profile"]["pictures"] = .bool(false)
    let hidden = make()
    let textOnly = try JSONDecoder().decode(WatchMedia.self, from: hidden.media.values.first!.encode())
    precondition(textOnly.image == nil && textOnly.article == media.article)
  }
}
