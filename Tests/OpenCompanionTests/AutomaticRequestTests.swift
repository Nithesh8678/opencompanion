import Testing

@testable import OpenCompanion

struct AutomaticRequestTests {
  @Test func distinguishesTeachingExecutionAndPrivacy() {
    let cases: [(String, AutomaticRequest)] = [
      ("How do I create a new table?", .guide),
      ("Guide me through opening a new chat", .guide),
      ("Open Notes and type Hello", .local),
      ("Could you take care of naming this project Amber Lantern for me?", .interpret),
      ("Please put my favourite album on for me", .interpret),
      ("Can you get this form ready for me?", .interpret),
      ("Hello!", .ordinary),
      ("Explain gravity", .ordinary),
      ("Show me the butterfly lifecycle visually in 3D", .ordinary),
      ("Don't click anything", .ordinary),
      ("Without screenshots, explain this", .ordinary),
      ("Delete the document", .restricted),
      ("Run a script", .restricted),
    ]
    for (text, expected) in cases {
      let policy = ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true)
      #expect(AutomaticRequest.route(text, policy: policy) == expected, "\(text)")
    }
  }
}
