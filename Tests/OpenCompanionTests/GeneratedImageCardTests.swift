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
    let title = try #require(card.subviews.compactMap { $0 as? NSTextField }.first)
    #expect(imageView.image === image)
    #expect(imageView.imageScaling == .scaleProportionallyUpOrDown)
    #expect(imageView.accessibilityLabel() == "Water cycle")
    #expect(title.stringValue == "Water cycle")
    #expect(card.bounds.contains(imageView.frame))
    #expect(!title.frame.intersects(imageView.frame))
  }
}
