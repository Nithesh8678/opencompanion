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
        "e0463b22a00090d77a40840c4efd74dd00ccbb2b6620b54520c5775345e0b10c"
      ),
      (
        .init(route: .notebook, includesExistingNotebook: false),
        "daf3a4a05d692f60c418f31962a3730396dfbdbe8aa1b6c7ba981187d19d3cbf"
      ),
      (
        .init(route: .notebook, includesExistingNotebook: true),
        "3368bfbb0de8627ba7704af50707b9bfc58b5035f4f56e79d438ed3b3f7984a4"
      ),
    ]
    for (policy, expected) in cases {
      let implicit = ReasoningProvider.baseInstructions(for: policy)
      let explicit = ReasoningProvider.baseInstructions(for: policy, sceneStart: .introductionFirst)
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
