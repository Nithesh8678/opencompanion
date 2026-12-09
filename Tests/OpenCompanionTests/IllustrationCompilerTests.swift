import CompanionCore
import Foundation
import Testing

@testable import OpenCompanion

struct IllustrationCompilerTests {
  private func compile(_ parts: String) throws -> ProviderUnit {
    let data = Data(#"{"type":"scene","parts":[\#(parts)],"narration":"Trace the edge."}"#.utf8)
    return try IllustrationCompiler.expand(JSONDecoder().decode(ProviderUnit.self, from: data))
  }

  @Test func repeatedContoursReflectAroundTheRequestedAxisAndKeepOneAnchor() throws {
    let unit = try compile(
      """
      {"id":"edge","shape":"outline","color":"#59CCAA","at":[2,1,0],"turn":[0,10,15],
       "points":[[0,0],[1,0],[0.5,1]],"size":[0.1,0.1],"copies":[[2,-1,0]],
       "mirrorX":1,"label":"Edge"}
      """)
    let doc = try ProviderSceneBoundary.applying(unit, to: SceneDocument(), baseRevision: 0)
    #expect(unit.focusID == "edge")
    #expect(doc.nodes.filter { $0.kind == .mesh }.count == 4)
    #expect(doc.nodes.last?.spatial3D?.labelAnchor?.targetID == "edge")
    let mirror = try #require(doc.nodes.first { $0.id == "edge-mirror" }?.spatial3D)
    #expect(mirror.transform.position.x == 0)
    #expect(mirror.transform.rotationDegrees.z == -15)
    guard case .extrusion(let path, _, _) = mirror.geometry else {
      Issue.record("Missing mirrored contour")
      return
    }
    #expect(path[1].x == -1)
    let arrow = try compile(
      ##"{"id":"direction","shape":"arrow","color":"#FFFFAA","points":[[1,2],[-1,2]],"size":[0.06]}"##
    )
    let next = try ProviderSceneBoundary.applying(arrow, to: doc, baseRevision: doc.revision)
    #expect(next.nodes.count == doc.nodes.count + 1)
    #expect(next.revision == 2)
    #expect(try JSONDecoder().decode(SceneDocument.self, from: JSONEncoder().encode(next)) == next)
  }

  @Test func radialInstancesAndRaisedBordersUseTheLocalPivot() throws {
    let unit = try compile(
      """
      {"id":"blade","shape":"outline","color":"#80C4DA","at":[3,2,0],
       "points":[[0,0],[0.5,0],[0.2,1]],"size":[0.12],"radial":[2,2,4],"border":"#324158"},
      {"id":"pin","shape":"dot","size":[0.12],"at":[2,2,0.1],"color":"#FFCC77"}
      """)
    let doc = try ProviderSceneBoundary.applying(unit, to: SceneDocument(), baseRevision: 0)
    let quarter = try #require(doc.nodes.first { $0.id == "blade-copy1" }?.spatial3D)
    #expect(abs(quarter.transform.position.x - 2) < 0.0001)
    #expect(abs(quarter.transform.position.y - 3) < 0.0001)
    #expect(quarter.transform.rotationDegrees.z == 90)
    #expect(doc.nodes.filter { $0.id.hasSuffix("-border") }.count == 4)
    let backing = try #require(doc.nodes.first { $0.id == "blade-border" }?.spatial3D)
    #expect(backing.transform.position.z < 0)
  }

  @Test func rotationKeepsCopiesRigidAndPreservesTheAuthoredPivot() throws {
    let unit = try compile(
      ##"{"id":"spoke","shape":"box","size":[0.2,0.4,0.1],"at":[3,1,0],"radial":[2,1,4],"spin":[2,1,30],"color":"#AACCFF"}"##
    )
    let doc = try ProviderSceneBoundary.applying(unit, to: SceneDocument(), baseRevision: 0)
    let initial = try doc.spatialWorldPoses(at: 0)
    let rotated = try doc.spatialWorldPoses(at: 3)
    let next = try #require(initial.first { $0.node.id == "spoke-copy1" }).transform.applying(
      to: .zero)
    let moved = try #require(rotated.first { $0.node.id == "spoke" }).transform.applying(to: .zero)
    #expect(zip(next.components, moved.components).allSatisfy { abs($0 - $1) < 0.0001 })
  }

  @Test func repeatedPathOriginDoesNotMoveAnAbsoluteDrawingOffCanvas() throws {
    let ocean = SceneNode(
      id: "water", kind: .path, x: 55, y: 380, fill: "#247DA8",
      points: [.init(x: 55, y: 395), .init(x: 350, y: 384), .init(x: 350, y: 500)])
    var local = ocean
    local.id = "local"
    local.points = [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 10, y: 10)]
    let raw = ProviderUnit(type: "scene", nodes: [ocean, local])
    let normalized = ProviderSceneBoundary.newIllustration(raw)
    #expect(normalized.nodes?.first?.y == 0)
    #expect(normalized.nodes?.first?.points == ocean.points)
    #expect(normalized.nodes?.last == local)
    let retained = try ProviderSceneBoundary.applying(raw, to: SceneDocument(), baseRevision: 0)
    #expect(retained.nodes.first?.y == 380)
  }

  @Test func copiedOffsetCurvesLandAtTheirAbsoluteCenters() throws {
    let unit = try compile(
      """
      {"id":"strand","shape":"sweep","color":"#66CA71",
       "points":[[1.4,0.9,0.04,0.035],[1.37,0.78,0.04,0.025]],
       "copies":[[1.65,0.84,0.04]]}
      """)
    let copy = try #require(unit.nodes?.first { $0.id == "strand-copy1" }?.spatial3D)
    let center = copy.transform.matrix.applying(to: .init(x: 1.385, y: 0.84, z: 0.04))
    #expect(abs(center.x - 1.65) < 0.0001)
    #expect(abs(center.y - 0.84) < 0.0001)
    #expect(abs(center.z - 0.04) < 0.0001)
  }

  @Test func invalidOrUnboundedRecipesCannotEnterTheDocument() {
    for payload in [
      ##"{"id":"x","shape":"arrow","color":"#123456","points":[[0,0],[0,0]],"size":[1]}"##,
      ##"{"id":"x","shape":"sweep","color":"#123456","points":[[1],[2]]}"##,
      ##"{"id":"x","shape":"sphere","color":"#123456","size":[1],"turn":[0]}"##,
      ##"{"id":"x","shape":"code","color":"#123456"}"##,
      ##"{"id":"x","shape":"sphere","color":"#123456","size":[1],"copies":["##
        + Array(repeating: "[0,1,0]", count: 25).joined(separator: ",") + "]}",
    ] {
      #expect(throws: (any Error).self) { try compile(payload) }
    }
  }

  @Test func newLessonsUseTheSameProductionContractWithoutChangingEditsOrGuidance() throws {
    for subject in ["butterfly life cycle", "sewing machine", "lunar eclipse"] {
      let policy = ResponsePolicy.resolve(
        text: "Show me the \(subject) in 3D", screenGuidanceEnabled: true)
      let prompt = ReasoningProvider.productionInstructions(for: policy)
      #expect(prompt.contains("mirrorX"))
      #expect(!prompt.contains(subject))
      let sample = try #require(prompt.split(separator: "\n").first { $0.hasPrefix("{") })
      let unit = try IllustrationCompiler.expand(
        JSONDecoder().decode(ProviderUnit.self, from: Data(sample.utf8)))
      let doc = try ProviderSceneBoundary.applying(unit, to: SceneDocument(), baseRevision: 0)
      #expect(doc.nodes.contains { $0.id == unit.focusID && $0.kind == .mesh })
    }
    for policy in [
      ResponsePolicy(route: .notebook, includesExistingNotebook: true),
      ResponsePolicy(route: .screenGuidance, includesExistingNotebook: false),
      ResponsePolicy(route: .notebook, includesExistingNotebook: false, requiredVisual: .diagram2D),
    ] {
      #expect(
        ReasoningProvider.productionInstructions(for: policy)
          == ReasoningProvider.baseInstructions(for: policy))
    }
  }
}
