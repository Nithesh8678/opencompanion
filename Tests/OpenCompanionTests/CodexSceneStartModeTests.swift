import CryptoKit
import Foundation
import Testing

@testable import OpenCompanion

struct CodexSceneStartModeTests {
  @Test func defaultPromptsMatchTheirRecordedContracts() {
    // Every policy now distinguishes the product's native renderer from the
    // current turn's output restrictions. The common capability preface is
    // intentional; route-specific contracts remain independently asserted.
    // Guidance separates ordered teaching tours from single advancing actions,
    // checks the original goal and grounds checkbox hit areas. Notebook
    // snapshots intentionally include the richer native geometry vocabulary and
    // spoken label cues, sweep geometry and physical 2D accessibility labels.
    // IllustrationCompilerTests separately covers the production compact format.
    let cases: [(ResponsePolicy, String)] = [
      (
        .init(route: .conversation, includesExistingNotebook: false),
        "15fb77eaa7beb740d4acd112c1e9dd845e5c8dad645707e350310d7356cf68bf"
      ),
      (
        .init(route: .screenGuidance, includesExistingNotebook: false),
        "be535947bb8ac4285b74f1e8e0e6b157a2159e7c13b6f1f36f5994f994a13910"
      ),
      (
        .init(route: .notebook, includesExistingNotebook: false),
        "91ba334885664b86d7b371cee93c7f470c2671c677cdfe740d7b3379aab8c29e"
      ),
      (
        .init(route: .notebook, includesExistingNotebook: true),
        "62d6a5d42ffc9242d0011c81c8e69897cc3e35e42b0140e062679b8d42a1e1e5"
      ),
    ]
    for (policy, expected) in cases {
      let implicit = ReasoningProvider.baseInstructions(for: policy)
      let explicit = ReasoningProvider.baseInstructions(for: policy, sceneStart: .introductionFirst)
      if policy.allowsNotebook && !policy.includesExistingNotebook {
        #expect(implicit.contains("Build while explaining."))
        #expect(ReasoningProvider.productionInstructions(for: policy).contains(
          "Introduce boards only when their idea is reached."))
      }
      #expect(implicit.utf8.elementsEqual(explicit.utf8))
      #expect(
        SHA256.hash(data: Data(implicit.utf8)).map { String(format: "%02x", $0) }.joined()
          == expected)
    }
  }

  @Test func candidateIsLimitedToTheNewStandaloneNdjsonScope() throws {
    let outputs: [CodexOutputMode] = [
      .ndjson, .structuredScene, .structuredUnifiedScene, .structuredSpatialSteps,
    ]
    let policies: [ResponsePolicy] = [
      .init(route: .conversation, includesExistingNotebook: false),
      .init(route: .screenGuidance, includesExistingNotebook: false),
      .init(route: .notebook, includesExistingNotebook: true),
      .init(route: .notebook, includesExistingNotebook: false),
    ]
    for output in outputs {
      for policy in policies {
        for image in [false, true] {
          for scene in [false, true] {
            try CodexSceneStartMode.introductionFirst.validate(
              policy: policy, hasImage: image, hasScene: scene, outputMode: output)
            let allowed =
              output == .ndjson && policy.allowsNotebook && !policy.includesExistingNotebook
              && !image && !scene
            if allowed {
              try CodexSceneStartMode.geometryFirst.validate(
                policy: policy, hasImage: image, hasScene: scene, outputMode: output)
            } else {
              #expect(throws: ProviderError.self) {
                try CodexSceneStartMode.geometryFirst.validate(
                  policy: policy, hasImage: image, hasScene: scene, outputMode: output)
              }
            }
          }
        }
      }
    }
  }

  @Test func geometryFirstRemovesIntroductionOrderingWithoutChangingSharedNativeContracts() {
    let policy = ResponsePolicy(route: .notebook, includesExistingNotebook: false)
    let original = ReasoningProvider.baseInstructions(for: policy)
    let candidate = ReasoningProvider.baseInstructions(for: policy, sceneStart: .geometryFirst)
    #expect(candidate != original)
    #expect(candidate.contains("FIRST complete output unit a small scene"))
    #expect(candidate.contains("brief attached narration, and focusID"))
    #expect(candidate.contains("complete the ENTIRE requested lesson in the SAME response"))
    #expect(candidate.contains("until every requested part and label has been included"))
    #expect(candidate.contains("Never stop after the first part or wait for a follow-up request"))
    #expect(!original.contains("complete the ENTIRE requested lesson in the SAME response"))
    #expect(candidate.contains("If no useful scene is appropriate, answer using text units only"))
    #expect(!candidate.contains("Start with one brief useful text unit"))
    #expect(!candidate.contains("Start with one brief text unit"))
    #expect(!candidate.contains("Standalone text units remain useful for the short introduction"))
    #expect(!candidate.contains("Use text to answer."))
    #expect(!candidate.contains(#"{"type":"target"#))

    // Everything outside the four explicitly changed ordering clauses must
    // remain verbatim: native schema, geometry/quality, revisions, narration,
    // bounded connectors, tool/privacy limits and permission are not ablated.
    let startupClauses = [
      "Start with one brief useful text unit in canonical type-then-text order. Follow with a small coherent visual relationship, then add useful detail progressively in separate complete scene units. A scene is permitted only when useful for the current requested explanation; it is never mandatory. Empty pages and generic titles are insufficient.",
      "Standalone text units remain useful for the short introduction or conclusion.",
      "Start with one brief text unit, then immediately emit a small first scene unit containing exactly ONE meaningful physical mesh and only a minimal assembly group if needed.",
      "Use text to answer.",
    ]
    var unchangedPieces = [original]
    for clause in startupClauses {
      #expect(original.contains(clause))
      unchangedPieces = unchangedPieces.flatMap { $0.components(separatedBy: clause) }
    }
    for piece in unchangedPieces where !piece.isEmpty { #expect(candidate.contains(piece)) }
    #expect(candidate.contains("scene is permitted only if it materially helps"))
    #expect(candidate.contains("it is not mandatory"))
    #expect(candidate.contains("No retained notebook is authorized for editing."))
  }

  @Test func unsupportedPromptRoutesAndTextOnlyRequestsDoNotAcquireTheCandidate() {
    for policy in [
      ResponsePolicy(route: .conversation, includesExistingNotebook: false),
      .init(route: .screenGuidance, includesExistingNotebook: false),
      .init(route: .notebook, includesExistingNotebook: true),
    ] {
      #expect(
        ReasoningProvider.baseInstructions(for: policy, sceneStart: .geometryFirst)
          == ReasoningProvider.baseInstructions(for: policy))
    }
    let textOnly = ResponsePolicy.resolve(
      text: "Text only. Explain a motor without a diagram.", screenGuidanceEnabled: false)
    #expect(!textOnly.allowsNotebook)
    #expect(throws: ProviderError.self) {
      try CodexSceneStartMode.geometryFirst.validate(
        policy: textOnly, hasImage: false, hasScene: false, outputMode: .ndjson)
    }
  }
}
