import CompanionCore
import Foundation
import Testing

@testable import OpenCompanion

struct DiagramInkTests {
  private func decode(_ json: String) throws -> ProviderUnit {
    try IllustrationCompiler.expand(JSONDecoder().decode(ProviderUnit.self, from: Data(json.utf8)))
  }

  @Test func streamedExamplesBuildOneEditableDrawing() throws {
    var document = SceneDocument()
    for line in DiagramInk.instructions.split(separator: "\n") where line.hasPrefix("{") {
      let beat = try decode(String(line))
      #expect(beat.ink == nil)
      #expect(beat.nodes?.contains { $0.id == beat.focusID } == true)
      document = try ProviderSceneBoundary.applying(beat, to: document, baseRevision: document.revision)
    }
    #expect(document.nodes.count == 3)
    #expect(document.nodes.first?.points.last?.x == 420)
    #expect(document.nodes.first { $0.id == "b" }?.accessibilityLabel == "Receiver")
    #expect(document.nodes.last?.text == "Receiver")
  }

  @Test func malformedOrMixedMarksFailAtomically() {
    for body in [
      #""ink":[]"#, #""ink":[["a","mesh","red",[1,2,3,4]]]"#,
      #""ink":[["a","path","red",[1,2,3,4,5]]]"#,
      #""ink":[["a","text","red",[1,2,3,4]]]"#,
      #""ink":[["a","ellipse","red",[1,2,3,4]]],"nodes":[]"#,
      #""ink":[["a","ellipse","red",[1,2,3,4]]],"parts":[]"#,
    ] {
      #expect(throws: (any Error).self) { try decode("{\"type\":\"scene\"," + body + "}") }
    }
  }
}
