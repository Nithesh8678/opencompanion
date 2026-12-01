import CompanionCore
import Testing

@testable import OpenCompanion

struct RequestedVisualTests {
  private let pageWidth = 120.0
  private let pageHeight = 80.0

  @Test func countsClippedStrokesAndPosedGeometryOnThePage() async throws {
    // Both endpoints lie outside the page, but the stroke crosses the canvas.
    let arrow = SceneNode(
      id: "flow", kind: .arrow, points: [.init(x: -40, y: 28), .init(x: 150, y: 28)])
    let group = SceneNode(id: "course", kind: .group, x: -150)
    let moving = SceneNode(
      id: "cycle", kind: .ellipse, x: 160, y: 50, width: 30, height: 20,
      color: "transparent", fill: "#449966", parentID: group.id)
    for nodes in [[arrow], [group, moving]] {
      let doc = try SceneDocument(width: pageWidth, height: pageHeight, nodes: nodes).validated()
      let present = try await RequestedVisual.diagram2D.hasDrawable(in: doc)
      #expect(present)
    }
  }

  @Test func excludesLabelsTransparentAncestryAndGeometryOutsideThePage() async throws {
    let group = SceneNode(id: "hidden", kind: .group, opacity: 0)
    let label = SceneNode(id: "title", kind: .text, x: 2, y: 2, text: "A title is not geometry")
    let hidden = SceneNode(id: "hidden-path", kind: .ellipse, width: 15, height: 15, parentID: group.id)
    let clear = SceneNode(
      id: "clear", kind: .rectangle, width: 20, height: 20, color: "#11223300", fill: "transparent")
    // Its bounds contain the entire page, but the outline itself is outside.
    let surround = SceneNode(id: "border", kind: .rectangle, x: -40, y: -40, width: 220, height: 180)
    let emptyPath = SceneNode(id: "empty", kind: .path, points: [.init(x: 10, y: 20)])
    let doc = try SceneDocument(
      width: pageWidth, height: pageHeight, nodes: [group, hidden, clear, label, surround, emptyPath]
    ).validated()
    let present = try await RequestedVisual.diagram2D.hasDrawable(in: doc)
    #expect(!present)
  }
}
