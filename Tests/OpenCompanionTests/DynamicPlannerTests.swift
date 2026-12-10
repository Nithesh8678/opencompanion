import Foundation
import Testing

@testable import OpenCompanion

struct DynamicPlannerTests {
  @Test func textOnlyRoutingAndScreenBoundCommands() throws {
    let routes: [(String, DynamicDecision)] = [
      (#"{"op":"chat","id":0,"value":"","body":""}"#, .chat),
      (#"{"op":"guide","id":0,"value":"","body":""}"#, .guide),
      (#"{"op":"inspect","id":0,"value":"","body":""}"#, .inspect),
      (
        #"{"op":"open","id":0,"value":"GitHub","body":"https://github.com"}"#,
        .open("GitHub", homepage: "https://github.com")
      ),
      (#"{"op":"open","id":0,"value":"Practice Editor","body":""}"#, .open("Practice Editor")),
      (
        #"{"op":"message","id":0,"value":"Study Room","body":"See you at 8:30!"}"#,
        .message("Study Room", "See you at 8:30!")
      ),
      (#"{"op":"play","id":0,"value":"Snowfall","body":""}"#, .play("Snowfall")),
      (#"{"op":"blocked","id":0,"value":"Which project?","body":""}"#, .blocked("Which project?")),
    ]
    for (raw, expected) in routes {
      #expect(try DynamicPlanner.decode(raw, hasScreen: false) == expected)
    }
    let actions: [(String, DynamicDecision)] = [
      (#"{"op":"press","id":31,"value":"","body":""}"#, .press(31)),
      (
        #"{"op":"press","id":31,"value":"Project name","body":"Morning Light"}"#,
        .pressThen(31, label: "Project name", text: "Morning Light")
      ),
      (
        #"{"op":"press","id":31,"value":"Library","body":""}"#,
        .pressThen(31, label: "Library", text: nil)
      ),
      (
        #"{"op":"fill","id":7,"value":"A \"quoted\" title: ☀","body":""}"#,
        .fill(7, "A \"quoted\" title: ☀")
      ),
      (
        #"{"op":"pressToFill","id":5,"value":"Title","body":"Morning Light"}"#,
        .pressToFill(5, label: "Title", text: "Morning Light")
      ),
      (
        #"{"op":"fillFinal","id":7,"value":"Morning Light","body":""}"#,
        .fillFinal(7, "Morning Light")
      ),
      (#"{"op":"scroll","id":1,"value":"down","body":""}"#, .scroll(1, down: true)),
      (#"{"op":"wait","id":0,"value":"","body":""}"#, .wait),
      (
        #"{"op":"done","id":0,"value":"Saved appears beside the title","body":""}"#,
        .done("Saved appears beside the title")
      ),
    ]
    for (raw, expected) in actions {
      #expect(try DynamicPlanner.decode(raw, hasScreen: true) == expected)
      #expect(throws: InvalidTaskDecision.self) { try DynamicPlanner.decode(raw, hasScreen: false) }
    }
  }

  @Test func rejectMalformedAmbiguousAndUnsupportedActions() {
    for raw in [
      #"{"op":"press","id":1,"id":2,"value":"","body":""}"#,
      #"{"op":"press","id":1,"value":"","body":"","x":10}"#,
      #"{"op":"press","id":-1,"value":"","body":""}"#,
      #"{"op":"press","id":1,"value":"","body":"send"}"#,
      #"{"op":"press","id":1,"value":" ","body":"name"}"#,
      #"{"op":"press","id":1,"value":"Project","body":"a\nreturn"}"#,
      #"{"op":"press","id":1,"value":"Project","body":"  "}"#,
      #"{"op":"pressToFill","id":1,"value":"","body":"Hello"}"#,
      #"{"op":"pressToFill","id":1,"value":"Title","body":""}"#,
      #"{"op":"pressToFill","id":1,"value":"Title","body":"a\nreturn"}"#,
      #"{"op":"fillFinal","id":1,"value":"","body":""}"#,
      #"{"op":"fillFinal","id":1,"value":"Title","body":"extra"}"#,
      #"{"op":"fill","id":1,"value":"Project","body":"extra"}"#,
      #"{"op":"scroll","id":1,"value":"sideways","body":""}"#,
      #"{"op":"fill","id":2,"value":"line\nreturn","body":""}"#,
      #"{"op":"message","id":0,"value":"Group","body":"\u202ehello"}"#,
      #"{"op":"open","id":0,"value":"/bin/sh","body":""}"#,
      #"{"op":"shell","id":0,"value":"whoami","body":""}"#,
      #"{"op":"done","id":0,"value":" ","body":""}"#,
      #"{"op":"inspect","id":0,"value":"","body":""}"#,
      String(repeating: "x", count: 16_385),
    ] {
      #expect(throws: InvalidTaskDecision.self) { try DynamicPlanner.decode(raw, hasScreen: true) }
    }
  }

  @Test func noImplicitDecisionOrMultipleReplies() async throws {
    let reply = DynamicReply()
    await #expect(throws: InvalidTaskDecision.self) { try await reply.read() }
    try await reply.accept("first")
    await #expect(throws: InvalidTaskDecision.self) { try await reply.accept("second") }
  }
}
