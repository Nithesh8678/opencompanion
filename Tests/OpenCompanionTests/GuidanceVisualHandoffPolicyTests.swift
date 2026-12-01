import Testing

@testable import OpenCompanion

struct GuidanceVisualHandoffPolicyTests {
  @Test(arguments: ["Show it in 3D", "Generate it in 3D", "Render that in 3D"])
  func explicitVisualShorthandRequiresAnArtifact(_ text: String) {
    let policy = ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true)
    #expect(policy.route == .notebook && policy.allowsNotebook)
    #expect(policy.requiredVisual == .spatial3D)
  }

  @Test(arguments: [
    "Explain it in text only, no 3D", "What does 3D mean?", "Don't show a 3D model",
  ])
  func optOutAndDefinitionDoNotRequireGeometry(_ text: String) {
    #expect(ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true).requiredVisual == nil)
  }

  @Test(arguments: [
    "Show it in 2D", "Draw a diagram of the water cycle", "Generate a flowchart of merge sort",
    "Explain pulleys with a diagram", "No screenshot. Draw a circuit diagram.",
  ])
  func explicitDrawingUsesTheDedicatedCanvasContract(_ text: String) {
    let policy = ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true)
    #expect(policy.route == .notebook && policy.requiredVisual == .diagram2D)
    let prompt = ReasoningProvider.baseInstructions(for: policy)
    #expect(prompt.contains("Begin with a small scene unit"))
    #expect(!prompt.contains("never mandatory"))
    #expect(!prompt.contains("labelAnchor"))
  }

  @Test(arguments: [
    "Explain how a rocket works", "Describe this diagram", "What does 2D mean?",
    "Please explain it in text only", "Guide me through creating a chart in Excel",
  ])
  func optionalVisualsAndScreenHelpDoNotRequireADrawing(_ text: String) {
    #expect(ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true).requiredVisual == nil)
  }

  @Test func bareFormatSwitchRequiresUserContext() {
    for (text, kind) in [("In 2D please", RequestedVisual.diagram2D), ("3D", .spatial3D)] {
      #expect(ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true).route == .conversation)
      let policy = ResponsePolicy.resolve(
        text: text, screenGuidanceEnabled: true, hasPreviousTopic: true)
      #expect(policy.route == .notebook && policy.requiredVisual == kind)
    }
  }

  @Test func turnRestrictionCannotRedefineProductCapabilities() {
    let policy = ResponsePolicy.resolve(text: "Hello", screenGuidanceEnabled: true)
    #expect(policy.route == .conversation)
    #expect(policy.instructions.contains("native host can display typed 2D and 3D scenes"))
    #expect(policy.instructions.contains("per-turn restriction"))
    #expect(!policy.allowsNotebook)
  }
}
