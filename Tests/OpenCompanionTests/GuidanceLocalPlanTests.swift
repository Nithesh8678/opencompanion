import Foundation
import Testing

@testable import OpenCompanion

struct GuidanceLocalPlanTests {
  private func frame() -> ScreenEvidence {
    ScreenEvidence(frameID: UUID(), revision: 1, capturedAt: ProcessInfo.processInfo.systemUptime,
      displayID: 1, foregroundPID: 12, foregroundName: "Fixture",
      screenRect: CGRect(x: 0, y: 0, width: 800, height: 600), image: Data(), semanticText: "")
  }

  @Test func literalRequestsRequireOneMatchingVisibleNativeControl() {
    var image = frame()
    let id = image.frameID
    func candidate(_ index: Int, native: Bool, enabled: Bool = true, x: Double = 0.2)
      -> ScreenGroundingCandidate
    {
      ScreenGroundingCandidate(
        id: ScreenGrounding.candidateID(frameID: id, index: index),
        source: native ? .accessibility : .ocr, role: native ? "AXButton" : "text",
        label: "Export", enabled: enabled, actionable: native, x: x, y: 0.3, width: 0.15, height: 0.1)
    }
    let button = candidate(0, native: true)
    let text = candidate(1, native: false)
    image.groundingCandidates = [button, text]
    #expect(DirectGuidance.target(for: "Where is Export?", in: image)?.advanceOn == "manual")
    #expect(DirectGuidance.target(for: "Click Export", in: image)?.candidateID == button.id)
    #expect(DirectGuidance.target(for: "Can you point to the Export button?", in: image)?.candidateID == button.id)
    #expect(DirectGuidance.target(for: "Click Export and send the file", in: image) == nil)
    #expect(DirectGuidance.target(for: "How can I open Export on this page?", in: image)?.candidateID == button.id)
    #expect(DirectGuidance.target(for: "Where can I find Export?", in: image)?.candidateID == button.id)
    var creation = image
    creation.groundingCandidates = [button, text].map {
      ScreenGroundingCandidate(id: $0.id, source: $0.source, role: $0.role, label: "New album",
        enabled: $0.enabled, actionable: $0.actionable, x: $0.x, y: $0.y,
        width: $0.width, height: $0.height)
    }
    #expect(DirectGuidance.target(for: "How do I create a new album?", in: creation)?.candidateID == button.id)
    #expect(DirectGuidance.target(for: "Create an album in another app", in: creation) == nil)
    for table in [[button], [text], [button, text, candidate(2, native: true)],
      [button, candidate(1, native: false, x: 0.7)], [candidate(0, native: true, enabled: false), text]]
    {
      image.groundingCandidates = table
      #expect(DirectGuidance.target(for: "Click Export", in: image) == nil)
    }
  }

  @Test func plansCannotInventAFieldValueOrRepeatTheSameControl() async {
    let field = ProviderTarget(x: 0.1, y: 0.2, width: 0.6, height: 0.1, instruction: "Enter title",
      advanceOn: "manual", awaitUser: true)
    let button = ProviderTarget(x: 0.1, y: 0.6, width: 0.1, height: 0.08, instruction: "Apply",
      advanceOn: "click")
    func plan(_ condition: GuidanceCondition, _ next: ProviderTarget) -> GuidanceLocalPlan? {
      GuidanceLocalPlan(source: frame(), first: field,
        plan: [.init(condition: condition, target: next)], goal: "Enter Summer and apply")
    }
    #expect(plan(.text("Winter"), button) == nil)
    #expect(plan(.text("Summer"), field) == nil)
    #expect(plan(.checked(false), button) == nil)
    let valid = plan(.text("Summer"), button)
    #expect(valid != nil)
    let missingProof = await valid?.confirmed(in: frame())
    #expect(missingProof == nil)
  }
}
