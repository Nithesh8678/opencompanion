import AppKit
import Testing

@testable import OpenCompanion

struct GuidanceFirstNavigationTests {
  private let albums = ProviderTarget(
    x: 0.05, y: 0.3, width: 0.15, height: 0.06,
    instruction: "Click Albums.", label: "Albums", advanceOn: "click")

  @Test func predictionsCarryOnlyTheExplicitNameAndStopBeforeUnspecifiedInput() {
    let goal = "Guide me through creating an album named Glacier Bay in this workspace. Show one step at a time and check that it was saved."
    let steps = GuidanceFirstNavigation.predictions(for: goal, first: albums)
    #expect(steps.map(\.entryValue) == [nil, "Glacier Bay", nil])
    #expect(steps.map(\.previousValue) == [nil, nil, "Glacier Bay"])
    let unnamed = GuidanceFirstNavigation.predictions(
      for: "Can you tell me how to create a new album?", first: albums)
    #expect(unnamed.map(\.entryValue) == [nil, ""])
    #expect(GuidanceFirstNavigation.predictions(for: "Create a playlist", first: albums).isEmpty)
    for unsupported in [
      "Do not create an album", "Create an album or folder", "Create an album and delete it",
      "Create a token named Example", "Create an album named Glacier but don't save it",
      "How do I create a new album without opening Albums?",
    ] {
      #expect(!GuidanceFirstNavigation.supports(unsupported))
    }
  }

  @MainActor @Test func sidebarNeedsAUniqueRowAndIndependentPageContext() async throws {
    let screen = try page(.sidebar)
    let target = await GuidanceFirstNavigation.target(for: "How do I create an album?", in: screen)
    #expect(target?.label == "Albums")
    #expect(target?.advanceOn == "click")
    let literal = await GuidanceFirstNavigation.target(for: "Show me how to open Reports", in: screen)
    #expect(literal?.label == "Reports")
    let matchingApp = await GuidanceFirstNavigation.target(
      for: "Create an album in the Synthetic dashboard", in: screen)
    #expect(matchingApp?.label == "Albums")
    let wrongApp = await GuidanceFirstNavigation.target(for: "Create an album in Elsewhere", in: screen)
    #expect(wrongApp == nil)
    for variation in [Page.duplicate, .noHeading] {
      let other = try page(variation)
      let ambiguous = await GuidanceFirstNavigation.target(for: "Make a new album", in: other)
      #expect(ambiguous == nil)
    }
  }

  @MainActor @Test func visibleActionWinsAndDisabledNativeEvidenceVetoesIt() async throws {
    var screen = try page(.action)
    let target = await GuidanceFirstNavigation.target(for: "Add an album", in: screen)
    #expect(target?.label == "New album")
    screen.groundingCandidates = [
      .init(id: ScreenGrounding.candidateID(frameID: screen.frameID, index: 1),
        source: .accessibility, role: "AXButton", label: "New album",
        enabled: false, actionable: false, x: 0.4, y: 0.4, width: 0.24, height: 0.12)
    ]
    let blocked = await GuidanceFirstNavigation.target(for: "Add an album", in: screen)
    #expect(blocked == nil)
  }

  @MainActor @Test func literalActionRequiresMatchingFreshNativeBounds() async throws {
    var screen = try page(.noHeading)
    func button(_ x: Double) -> ScreenGroundingCandidate {
      .init(id: ScreenGrounding.candidateID(frameID: screen.frameID, index: 1),
        source: .accessibility, role: "AXLink", label: "Reports",
        enabled: true, actionable: true, x: x, y: 0.39, width: 0.20, height: 0.11)
    }
    screen.groundingCandidates = [button(0.03)]
    let exact = await GuidanceFirstNavigation.target(for: "Where do I find Reports?", in: screen)
    #expect(exact?.candidateID == screen.groundingCandidates.first?.id)
    screen.groundingCandidates = [button(0.67)]
    let moved = await GuidanceFirstNavigation.target(for: "Open Reports", in: screen)
    #expect(moved == nil)
  }

  private enum Page { case sidebar, noHeading, duplicate, action }

  @MainActor private func page(_ page: Page) throws -> ScreenEvidence {
    let bitmap = try #require(NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 700, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0))
    let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    NSColor.white.setFill()
    NSBezierPath(rect: CGRect(x: 0, y: 0, width: 1000, height: 700)).fill()
    func text(_ value: String, _ x: CGFloat, _ y: CGFloat, size: CGFloat = 30, white: Bool = false) {
      (value as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
        .font: NSFont.boldSystemFont(ofSize: size),
        .foregroundColor: white ? NSColor.white : NSColor.black,
      ])
    }
    NSColor.lightGray.setFill()
    NSBezierPath(rect: CGRect(x: 30, y: 514, width: 200, height: 66)).fill()
    text("Library", 50, 530)
    text("Albums", 50, 450)
    text("Reports", 50, 370)
    if page != .noHeading { text("Library", 400, 500, size: 58) }
    if page == .duplicate { text("Albums", 400, 300) }
    if page == .action {
      NSColor(calibratedRed: 0.18, green: 0.22, blue: 0.65, alpha: 1).setFill()
      NSBezierPath(rect: CGRect(x: 400, y: 350, width: 240, height: 76)).fill()
      text("New album", 438, 369, white: true)
    }
    let data = try #require(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
    return ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: 1, displayID: 1, foregroundPID: 77,
      foregroundName: "Synthetic", screenRect: CGRect(x: 0, y: 0, width: 1000, height: 700),
      image: data, semanticText: "", imageWidth: 1000, imageHeight: 700)
  }
}
