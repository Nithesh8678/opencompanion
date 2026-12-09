import Foundation
import Testing

@testable import OpenCompanion

struct ProviderTargetGroundingTests {
  @Test func candidateOnlyTargetCanBeDecodedWithoutFabricatedCoordinates() throws {
    let target = try decode(
      #"{"candidateID":"current-frame-control","instruction":"Click New task.","advanceOn":"click"}"#
    )
    #expect(target.candidateID == "current-frame-control")
    #expect(target.width == 0 && target.height == 0)
    #expect(target.instruction == "Click New task.")
  }

  @Test func legacyCoordinateTargetsRetainGeometryAndRequireAllBounds() throws {
    let target = try decode(
      #"{"x":0.2,"y":0.3,"width":0.04,"height":0.05,"instruction":"Click the icon."}"#)
    #expect(target.candidateID == nil)
    #expect(target.x == 0.2 && target.y == 0.3)
    #expect(target.width == 0.04 && target.height == 0.05)
    #expect(throws: (any Error).self) {
      try decode(#"{"instruction":"Click the icon."}"#)
    }
  }

  @Test func explicitNullCandidateDoesNotAuthorizeOmittedCoordinates() {
    #expect(throws: (any Error).self) {
      try decode(#"{"candidateID":null,"instruction":"Click the icon."}"#)
    }
  }

  @Test func compactModesPreserveGroundingAndInteractionBoundaries() throws {
    let click = try decode(#"["click","C1","Profile","Click Profile."]"#)
    #expect(click.candidateID == "C1" && click.pixelBounds == nil)
    #expect(click.advanceOn == "click" && click.awaitUser == nil)
    #expect(click.width == 0 && click.height == 0 && click.shape == "ellipse")

    let entry = try decode(#"["continue",[10,20.5,100,30],"Name","Enter a name."]"#)
    #expect(entry.pixelBounds == .init(x: 10, y: 20.5, width: 100, height: 30))
    #expect(entry.candidateID == nil && entry.advanceOn == "manual" && entry.awaitUser == true)

    let tour = try decode(#"["explain","C2","Résumé","This shows your résumé."]"#)
    #expect(tour.advanceOn == "manual" && tour.awaitUser == nil)
    #expect(tour.label == "Résumé" && tour.instruction == "This shows your résumé.")
  }

  @Test(arguments: [
    #"["execute","C1","Save","Save it."]"#,
    #"["click"," ","Save","Save it."]"#,
    #"["click",[0,1,2],"Save","Save it."]"#,
    #"["click",[0,1,2,3,4],"Save","Save it."]"#,
    #"["click",[0,1,0,3],"Save","Save it."]"#,
    #"["click",[-1,1,2,3],"Save","Save it."]"#,
    #"["click","C1","Save",""]"#,
    #"["click","C1","Save","Save it.",true]"#,
  ])
  func invalidCompactTargetsCannotCreateActions(_ line: String) {
    #expect(throws: (any Error).self) { try decode(line) }
  }

  private actor Received {
    var units: [ProviderUnit] = []
    var previews: [ProviderTextPreview] = []
    func preview(_ value: ProviderTextPreview) { previews.append(value) }
    func append(_ unit: ProviderUnit) { units.append(unit) }
  }

  @Test func previewCannotCountAsContentOrCarryASecondPayload() async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    for line in [
      #"{"type":"lookahead","target":["click","C2","Save","Click Save."],"text":"wrong"}"#,
      #"{"type":"lookahead","target":["click",[]]}"#,
      #"{"type":"lookahead","target":["explain","C1","A","B"]}"#,
      #"{"type":"lookahead"}"#,
    ] {
      try await stream.append(line + "\n", onUnit: { await received.append($0) })
    }
    let units = await received.units
    #expect(stream.acceptedUnits == 0)
    #expect(units.count == 1)
    let hint = try #require(units.first)
    #expect(hint.type == "lookahead" && hint.target?.candidateID == "C2" && hint.text == nil)
  }

  @Test func conditionalPlanPreservesExactValuesAndOrderedStepsWithoutArmingActions() async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    let line = #"""
      {"type":"lookahead","text":"ignore","plan":[["Café  No. 2",["click","C2","Alerts","Enable alerts."]],[true,["continue",[5,7,120,32],"Tag","Type the tag."]],["false",["click","C4","Apply","Apply changes."]]]}
      """#
    for character in line + "\n" {
      try await stream.append(String(character), onUnit: { await received.append($0) })
    }
    let units = await received.units
    #expect(stream.acceptedUnits == 0)
    try #require(units.count == 1)
    #expect(units[0].target == nil && units[0].text == nil)
    let plan = try #require(units[0].plan)
    #expect(plan.map(\.condition) == [.text("Café  No. 2"), .checked(true), .text("false")])
    #expect(plan.map { $0.target.advanceOn } == ["click", "manual", "click"])
    #expect(plan[1].target.awaitUser == true)
    #expect(plan[1].target.pixelBounds == .init(x: 5, y: 7, width: 120, height: 32))
  }

  @Test func malformedPlansDropAtomicallyAndPreserveTheCurrentAction() async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    let click = #"["click","C2","Start","Click Start."]"#
    let valid = "[false,\(click)]"
    let oversized = String(repeating: "a", count: 129)
    let plans = [
      "[]", "[\(valid),[null,\(click)]]", "[[0,\(click)]]", "[[true,\(click),1]]",
      #"[[true,["explain","C2","Start","Start here."]]]"#,
      #"[[true,{"candidateID":"C2","instruction":"Start","advanceOn":"click"}]]"#,
      "[[\" \",\(click)]]", "[[\"a\\nb\",\(click)]]", "[[\"\(oversized)\",\(click)]]",
      "[\(valid),\(valid),\(valid),\(valid)]", "[\(valid)],\"target\":\(click)",
    ]
    let primary = #"{"type":"target","target":["click","C1","Open","Click Open."]}"#
    try await stream.append(primary + "\n", onUnit: { await received.append($0) })
    for plan in plans {
      let line = "{\"type\":\"lookahead\",\"plan\":\(plan)}\n"
      try await stream.append(line, onUnit: { await received.append($0) })
    }
    let units = await received.units
    #expect(stream.acceptedUnits == 1)
    #expect(units.count == 1 && units.first?.target?.candidateID == "C1")
  }

  @Test func primaryStreamsBeforePreviewAndBadHintsDoNotInvalidateIt() async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    let primary = #"{"type":"target","target":["click","C1","Open","Click Open."]}"#
    try await stream.append(primary + "\n" + #"{"type":"look"#, onUnit: { await received.append($0) })
    #expect(stream.acceptedUnits == 1)
    let first = await received.units.first
    #expect(first?.target?.candidateID == "C1")
    try await stream.append(#"ahead","target":false}"# + "\n", onUnit: { await received.append($0) })
    #expect(stream.acceptedUnits == 1)
    do {
      try await stream.append(#"{"type":"target","target":false}"# + "\n", onUnit: { _ in })
      Issue.record("Malformed primary target was silently ignored.")
    } catch {}
  }

  @Test func firstGeometryArrivesOnceBeforeWordsAndNeverArmsTheClick() async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    let prefix = #" { "type": "target", "target": ["click", [1, 2.5, 30, 40]"#
    for character in prefix {
      try await stream.append(
        String(character), onUnit: { await received.append($0) },
        onText: { await received.preview($0) })
    }
    let previews = await received.previews
    #expect(previews.count == 1)
    let preview = try #require(previews.first)
    #expect(!preview.isComplete && preview.unitID == 0 && preview.text.isEmpty)
    let geometry = try #require(preview.guidanceGeometry)
    #expect(geometry.pixelBounds == .init(x: 1, y: 2.5, width: 30, height: 40))
    #expect(geometry.advanceOn == "manual" && geometry.awaitUser == nil)
    #expect(geometry.instruction.isEmpty && geometry.label == nil)
    #expect(stream.acceptedUnits == 0)
    for suffix in [#", "Save", "Click"#, #" Save."]}"#, "\n"] {
      try await stream.append(
        suffix, onUnit: { await received.append($0) }, onText: { await received.preview($0) })
    }
    let finalPreviews = await received.previews
    let units = await received.units
    #expect(finalPreviews == previews)
    #expect(units.count == 1 && stream.acceptedUnits == 1)
    #expect(units.first?.target?.advanceOn == "click")
    #expect(units.first?.target?.instruction == "Click Save.")
  }

  @Test func candidatePreviewNeverSuppliesTextAndCannotRescueABrokenLine() async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    try await stream.append(
      #"{"type":"target","target":["continue","gnd:123-abc:5","Untrusted words"#,
      onUnit: { await received.append($0) }, onText: { await received.preview($0) })
    let previews = await received.previews
    let geometry = try #require(previews.first?.guidanceGeometry)
    #expect(geometry.candidateID == "gnd:123-abc:5" && geometry.pixelBounds == nil)
    #expect(geometry.label == nil && geometry.instruction.isEmpty && geometry.awaitUser == nil)
    do {
      try await stream.finish(onUnit: { await received.append($0) })
      Issue.record("Truncated target succeeded.")
    } catch {}
    let units = await received.units
    #expect(units.isEmpty && stream.acceptedUnits == 0)
  }

  @Test(arguments: [
    #"{"type":"lookahead","target":["click","C1","#,
    #"{"type":"target","target":["click","C1"#,
    #"{"type":"target","target":["click","bad\u0000id","#,
    #"{"type":"target","target":["execute","C1","#,
    #"{"type":"target","target":["click",[1,2,3,4"#,
    #"{"type":"target","target":["click",[1,2,3,4,5],"#,
    #"{"type":"target","target":["click",[1,2,0,4],"#,
    #"{"type":"target","target":["click",[1,2,3e999,4],"#,
    #"{"type":"target","target":["click","C1",false"#,
    #"{"type":"target","extra":1,"target":["click","C1","#,
    #"{"type":"target","target":{"candidateID":"C1","#,
    #"{"type":"lookahead"}"# + "\n" + #"{"type":"target","target":["click","C1","#,
    #"{"type":"target","target":["explain","C1","A","B"]}"# + "\n"
      + #"{"type":"target","target":["click","C2","#,
  ])
  func onlyCompleteGeometryOnTheFirstOrderedTargetCanPreview(_ partial: String) async throws {
    var stream = ProviderTextStreamDecoder()
    let received = Received()
    try await stream.append(
      partial, onUnit: { await received.append($0) }, onText: { await received.preview($0) })
    let previews = await received.previews
    #expect(previews.isEmpty)
  }

  private func decode(_ json: String) throws -> ProviderTarget {
    try JSONDecoder().decode(ProviderTarget.self, from: Data(json.utf8))
  }
}
