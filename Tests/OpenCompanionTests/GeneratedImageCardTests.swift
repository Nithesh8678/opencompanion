import AppKit
import Testing

@testable import OpenCompanion

@MainActor struct GeneratedImageCardTests {
  @Test(arguments: [CGSize(width: 300, height: 800), CGSize(width: 900, height: 400)])
  func displaysTheSuppliedPictureBelowItsTitleWithoutDistortingIt(_ size: CGSize) throws {
    let image = NSImage(size: size)
    let card = GeneratedImageCard.makeContent(
      image: image, title: "Water cycle", size: CGSize(width: 360, height: 260))
    let imageView = try #require(card.subviews.compactMap { $0 as? NSImageView }.first)
    // The shared title strip is installed by present() after creating the content.
    // The mounted workspace test checks the actual strip and its title.
    let header = CGRect(x: 0, y: card.bounds.maxY - LessonWindowChrome.height,
      width: card.bounds.width, height: LessonWindowChrome.height)
    #expect(imageView.image === image)
    #expect(imageView.imageScaling == .scaleProportionallyUpOrDown)
    #expect(imageView.accessibilityLabel() == "Water cycle")
    #expect(card.bounds.contains(imageView.frame))
    #expect(!header.intersects(imageView.frame))
    card.setFrameSize(CGSize(width: 490, height: 360))
    #expect(card.bounds.contains(imageView.frame))
    #expect(imageView.frame.maxY == card.bounds.maxY - LessonWindowChrome.height)
  }
}
