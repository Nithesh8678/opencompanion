import AppKit
import Testing

@testable import OpenCompanion

struct VisibleFormIndexTests {
  private let bounds = CGRect(x: 0.2, y: 0.35, width: 0.58, height: 0.09)

  @Test func bindsOnlyTheLiteralFirstEntryAndKeepsItsCase() throws {
    let index = VisibleFormIndex(fields: [
      .init(label: "Album name", bounds: bounds), .init(label: "Destination", bounds: bounds),
    ])
    for (question, value) in [
      ("Help me name this shared album Winter 23, then select its cover", "Winter 23"),
      ("Set the Destination field to São Paulo", "São Paulo"),
      ("Type West-14 into Destination", "West-14"),
    ] {
      let target = try #require(index.target(for: question))
      #expect(target.instruction.contains("“\(value)”"))
      #expect(target.advanceOn == "manual")
      #expect(target.awaitUser == true)
      #expect(target.x == bounds.minX && target.y == bounds.minY)
      #expect(target.width == bounds.width && target.height == bounds.height)
    }
  }

  @Test func declinesCorrectionsUnclearValuesAndDuplicateLabels() {
    let field = VisibleFormIndex.Field(label: "Destination", bounds: bounds)
    let index = VisibleFormIndex(fields: [field])
    for question in [
      "Don't set Destination to Paris", "Set Destination to Paris, actually Berlin",
      "Set Destination to Paris then cancel", "Set Destination to Paris or London",
      "Set Destination to something", "Set Origin to Paris", "Where is Destination?",
    ] {
      #expect(index.target(for: question) == nil)
    }
    let duplicate = VisibleFormIndex(fields: [field, field])
    #expect(duplicate.target(for: "Set Destination to Paris") == nil)
  }

  @MainActor @Test func indexesAnUnrelatedRenderedFieldAndRejectsExistingInk() async throws {
    let blank = await VisibleFormIndex.build(try image(filled: false))
    let target = try #require(blank.target(for: "Enter Cardiff in Destination"))
    #expect(abs(target.x - 0.125) < 0.01)
    #expect(abs(target.y - 0.35) < 0.01)
    #expect(abs(target.width - 0.75) < 0.01)
    let filled = await VisibleFormIndex.build(try image(filled: true))
    #expect(filled.target(for: "Enter Cardiff in Destination") == nil)
  }

  @MainActor private func image(filled: Bool) throws -> ScreenEvidence {
    let bitmap = try #require(NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 400, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0))
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    NSColor.white.setFill()
    NSBezierPath(rect: CGRect(x: 0, y: 0, width: 800, height: 400)).fill()
    let style: [NSAttributedString.Key: Any] = [
      .font: NSFont.boldSystemFont(ofSize: 36), .foregroundColor: NSColor.black,
    ]
    ("Destination" as NSString).draw(at: CGPoint(x: 100, y: 278), withAttributes: style)
    NSColor.darkGray.setStroke()
    let box = NSBezierPath(rect: CGRect(x: 100, y: 174, width: 600, height: 86))
    box.lineWidth = 3
    box.stroke()
    if filled {
      ("London" as NSString).draw(at: CGPoint(x: 125, y: 198), withAttributes: style)
    }
    let data = try #require(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
    return ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: 1, displayID: 1, foregroundPID: 77,
      foregroundName: "Synthetic", screenRect: CGRect(x: 0, y: 0, width: 800, height: 400),
      image: data, semanticText: "", imageWidth: 800, imageHeight: 400)
  }
}
