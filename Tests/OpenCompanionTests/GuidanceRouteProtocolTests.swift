import Foundation
import Testing

@testable import OpenCompanion

struct GuidanceRouteProtocolTests {
  private actor Inbox {
    var units: [ProviderUnit] = []
    func append(_ unit: ProviderUnit) { units.append(unit) }
  }

  @Test func firstTargetCarriesTheEntireConditionalRouteAcrossChunkBoundaries() async throws {
    let prompt = ReasoningProvider.baseInstructions(
      for: ResponsePolicy(route: .screenGuidance, includesExistingNotebook: false))
    let example = try #require(prompt.split(separator: "\n").first { $0.contains(#""route":["#) })
    let inbox = Inbox()
    var stream = ProviderTextStreamDecoder()
    for character in example + "\n" {
      try await stream.append(String(character), onUnit: { await inbox.append($0) })
    }
    let units = await inbox.units
    #expect(stream.acceptedUnits == 1)
    let unit = try #require(units.first)
    #expect(unit.target?.advanceOn == "click")
    let route = try #require(unit.route)
    try #require(route.count == 3)
    #expect(route[0].labels.contains("New folder"))
    #expect(route[1].entryValue == "Atlas")
    #expect(route[2].previousValue == route[1].entryValue)
    #expect(route[2].entryValue == nil)
    #expect(route[2].landmarks.contains("Folder name"))
  }

  @Test func optionalRouteCanNeverArmAnActionByItself() async throws {
    let inbox = Inbox()
    var stream = ProviderTextStreamDecoder()
    let line = #"{"type":"lookahead","route":[[["Subject"],"",null,["Message"]]],"text":"ignore"}"#
    try await stream.append(line + "\n", onUnit: { await inbox.append($0) })
    let units = await inbox.units
    #expect(stream.acceptedUnits == 0)
    let unit = try #require(units.first)
    #expect(unit.route?.first?.entryValue == "")
    #expect(unit.text == nil && unit.target == nil)
  }

  @Test func malformedPredictionNeverLosesTheCurrentTargetOrRetainsAPartialChain() throws {
    let click = #"[["Go"],null,null,["Panel"]]"#
    let entry = #"[["Name"],"Café  2",null,["Editor"]]"#
    let tooLong = String(repeating: "a", count: 129)
    let malformed = [
      "[]", "[\(Array(repeating: click, count: 5).joined(separator: ","))]",
      #"[[[],null,null,["Title"]]]"#,
      #"[[["A","B","C","D"],null,null,["Title"]]]"#,
      #"[[["A"],null,null,[]]]"#,
      #"[[["A"],null,null,["Title"],[1,2,3,4]]]"#,
      #"[[["A\nB"],null,null,["Title"]]]"#,
      #"[[["A"],null,true,["Title"]]]"#,
      #"[[["A"]," ",null,["Title"]]]"#,
      #"[[["A"],"",null,["Title"]],[["Next"],null,"",["Title"]]]"#,
      "[[[\"\(tooLong)\"],null,null,[\"Title\"]]]",
      "[\(entry),\(click)]",
      "[\(entry),[[\"Next\"],null,\"Café 2\",[\"Editor\"]]]",
    ]
    for route in malformed {
      let json = #"{"type":"target","target":["click","C1","Start","Start here."],"route":\#(route)}"#
      let unit = try JSONDecoder().decode(ProviderUnit.self, from: Data(json.utf8))
      #expect(unit.target?.candidateID == "C1")
      #expect(unit.route == nil)
    }
  }
}
