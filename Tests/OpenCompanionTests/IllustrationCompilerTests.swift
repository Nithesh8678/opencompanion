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
