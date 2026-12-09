import AppKit
import Testing

@testable import OpenCompanion

struct GuidanceNavigationVerifierTests {
  private let click = ProviderTarget(
    x: 0.06, y: 0.1, width: 0.18, height: 0.09, instruction: "Open albums", advanceOn: "click")
  private let create = GuidanceRouteStep(
    labels: ["Create album", "New album"], entryValue: nil, previousValue: nil, landmarks: ["Albums"])

  @MainActor @Test func requiresNewContextAndAUniqueActionableDestination() async throws {
    let before = try page(.home, at: 1)
    let index = await GuidanceNavigationVerifier.index(before)
    for variation in [Page.list, .duplicate, .plain, .muted, .wrongHeading] {
      let after = try page(variation, at: 2)
      let result = await GuidanceNavigationVerifier.confirmed(
        previous: click, source: before, refreshed: after, step: create, goal: "Create an album",
        sourceIndex: index)
      if variation == .list {
        let button = try #require(result)
        #expect(button.advanceOn == "click")
        #expect(abs(button.x - 0.30) < 0.02)
        #expect(abs(button.width - 0.24) < 0.02)
      } else {
        #expect(result == nil)
      }
    }
  }

  @MainActor @Test func rejectsStaleFramesDisabledNativeEvidenceAndChangesOfScope() async throws {
    let before = try page(.home, at: 1)
    let after = try page(.list, at: 2)
    var disabled = after
    disabled.groundingCandidates = [
      .init(id: "disabled", source: .accessibility, role: "AXButton", label: "New album",
        enabled: false, actionable: true, x: 0.30, y: 0.35, width: 0.24, height: 0.12)
    ]
    var other = after
    other.windowID = 9
    var stale = after
    stale.frameID = before.frameID
    var unchanged = after
    unchanged.capturedAt = 3
    unchanged.frameID = UUID()
    for (source, fresh) in [(before, disabled), (before, other), (before, stale), (after, unchanged)] {
      let result = await GuidanceNavigationVerifier.confirmed(
        previous: click, source: source, refreshed: fresh, step: create, goal: "Create an album")
      #expect(result == nil)
    }
    let wrongIndex = await GuidanceNavigationVerifier.index(after)
    let wrong = await GuidanceNavigationVerifier.confirmed(
      previous: click, source: before, refreshed: after, step: create, goal: "Create an album",
      sourceIndex: wrongIndex)
    #expect(wrong == nil)
  }

  @MainActor @Test func cachedRecognitionRequiresTheExactEncodedPixels() async throws {
    let before = try page(.home, at: 1)
    var after = try page(.list, at: 2)
    after.navigationText = await GuidanceNavigationVerifier.read(
      after.image, width: after.imageWidth, height: after.imageHeight)
    #expect(after.navigationText != nil)
    let verified = await GuidanceNavigationVerifier.confirmed(
      previous: click, source: before, refreshed: after, step: create, goal: "Create an album")
    #expect(verified?.label == "New album")

    // The control stays in the same place. Reusing the old heading would
    // incorrectly authorize a mark on the wrong page.
    after.image = try page(.wrongHeading, at: 2).image
    let changed = await GuidanceNavigationVerifier.confirmed(
      previous: click, source: before, refreshed: after, step: create, goal: "Create an album")
    #expect(changed == nil)
    let sourceIndex = await GuidanceNavigationVerifier.index(before)
    var changedSource = before
    changedSource.image = after.image
    let staleSource = await GuidanceNavigationVerifier.confirmed(
      previous: click, source: changedSource, refreshed: try page(.list, at: 3), step: create,
      goal: "Create an album", sourceIndex: sourceIndex)
    #expect(staleSource == nil)
  }

  @MainActor @Test func fieldRequiresBlankBoxAndExactRequestedEditBeforeSave() async throws {
    let list = try page(.list, at: 1)
    let blank = try page(.editor, at: 2)
    let goal = "Create an album called Glacier"
    let fieldStep = GuidanceRouteStep(
      labels: ["Album title"], entryValue: "Glacier", previousValue: nil, landmarks: ["Edit details"])
    let result = await GuidanceNavigationVerifier.confirmed(
      previous: click, source: list, refreshed: blank, step: fieldStep, goal: goal)
    let field = try #require(result)
    #expect(field.awaitUser == true)
    let save = GuidanceRouteStep(
      labels: ["Save album"], entryValue: nil, previousValue: "Glacier", landmarks: ["Album title"])
    for variation in [Page.correct, .incorrect] {
      let edited = try page(variation, at: 3)
      let destination = await GuidanceNavigationVerifier.confirmed(
        previous: field, source: blank, refreshed: edited, step: save, goal: goal)
      #expect((destination?.label == "Save album") == (variation == .correct))
      let occupied = await GuidanceNavigationVerifier.confirmed(
        previous: click, source: list, refreshed: edited, step: fieldStep, goal: goal)
      #expect(occupied == nil)
    }
  }

  @MainActor @Test func drawerRequiresNewContextAndReviewsOccupiedNativeFields() async throws {
    let list = try page(.behindDrawer, at: 1)
    let step = GuidanceRouteStep(labels: ["Name"], entryValue: "Glacier", previousValue: nil,
      landmarks: ["New album", "Create new album"])
    for variant in [Page.drawer, .unrelatedDrawer, .wrongLocation] {
      var drawer = try page(variant, at: 2)
      // Report OCR differences separately from failures in drawer matching.
      let index = await GuidanceNavigationVerifier.index(drawer)
      let lines = try #require(index).lines
      let recognized = lines.filter(\.confident).map(\.key)
      #expect(recognized.filter { $0 == "name" }.count == 2, "Recognized \(recognized)")
      #expect(recognized.contains("forest"), "Recognized \(recognized)")
      if variant != .unrelatedDrawer {
        #expect(recognized.contains("create a new album in team"), "Recognized \(recognized)")
      }
      let pixelsAlone = await GuidanceNavigationVerifier.confirmed(
        previous: click, source: list, refreshed: drawer, step: step, goal: "Create Glacier")
      #expect(pixelsAlone == nil)
      drawer.groundingCandidates = [
        .init(id: ScreenGrounding.candidateID(frameID: drawer.frameID, index: 1),
          source: .accessibility, role: "AXTextField", label: "Name", enabled: true,
          actionable: false, x: variant == .wrongLocation ? 0.03 : 0.46, y: 0.40,
          width: 0.49, height: 0.12)
      ]
      let result = await GuidanceNavigationVerifier.confirmed(
        previous: click, source: list, refreshed: drawer, step: step, goal: "Create Glacier")
      if variant == .drawer {
        #expect(result?.instruction == "Check the Name field.")
        #expect(result?.awaitUser == true)
      } else { #expect(result == nil) }
    }
  }

  private enum Page {
    case home, list, duplicate, plain, muted, wrongHeading, editor, correct, incorrect
    case behindDrawer, drawer, unrelatedDrawer, wrongLocation
  }

  @MainActor private func page(_ page: Page, at time: TimeInterval) throws -> ScreenEvidence {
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
    func text(_ value: String, _ x: CGFloat, _ y: CGFloat, white: Bool = false) {
      (value as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
        .font: NSFont.boldSystemFont(ofSize: 30), .foregroundColor: white ? NSColor.white : NSColor.black,
      ])
    }
    func button(_ value: String, _ y: CGFloat, muted: Bool = false) {
      if page != .plain {
        (muted ? NSColor.gray : NSColor(calibratedRed: 0.18, green: 0.22, blue: 0.65, alpha: 1)).setFill()
        NSBezierPath(rect: CGRect(x: 300, y: y, width: 240, height: 76)).fill()
      }
      text(value, 338, y + 19, white: page != .plain)
    }
    text("Photo library", 50, 612)
    switch page {
    case .home: text("Overview", 300, 500)
    case .behindDrawer, .drawer, .unrelatedDrawer, .wrongLocation:
      // The original opener and a matching list column remain visible.
      // Stagger the list and drawer baselines. Vision can combine horizontally
      // aligned text across columns or split a long heading near the image edge.
      text("New album", 60, 355)
      text("Name", 60, 190)
      if page != .behindDrawer {
        text(page == .unrelatedDrawer ? "Edit old album" : "Create a new album in Team", 460, 550)
        text("Name", 460, 445)
        NSColor.darkGray.setStroke()
        let box = NSBezierPath(rect: CGRect(x: 460, y: 336, width: 490, height: 84))
        box.lineWidth = 4
        box.stroke()
        text("Forest", 502, 359)
      }
    case .editor, .correct, .incorrect:
      text("Edit details", 300, 510)
      text("Album title", 300, 422)
      NSColor.darkGray.setStroke()
      let box = NSBezierPath(rect: CGRect(x: 300, y: 314, width: 570, height: 84))
      box.lineWidth = 4
      box.stroke()
      if page != .editor { text(page == .correct ? "Glacier" : "Forest", 322, 336) }
      button("Save album", 205, muted: page == .editor)
    default:
      text(page == .wrongHeading ? "Favorites" : "Albums", 300, 510)
      button("New album", 370, muted: page == .muted)
      if page == .duplicate { button("New album", 190) }
    }
    let data = try #require(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
    return ScreenEvidence(
      frameID: UUID(), revision: UInt64(time), capturedAt: time, displayID: 1, foregroundPID: 77,
      foregroundName: "Synthetic", screenRect: CGRect(x: 0, y: 0, width: 1000, height: 700),
      image: data, semanticText: "", imageWidth: 1000, imageHeight: 700)
  }
}
