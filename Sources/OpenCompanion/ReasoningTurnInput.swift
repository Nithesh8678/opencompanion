import CompanionCore
import Foundation

/// Immutable input assembled by the host before provider dispatch. Injected
/// responders exercise the same admission callbacks without opening a transport.
struct ReasoningTurnInput: Sendable {
  let messages: [ChatLine]
  let context: String
  let image: Data?
  let scene: SceneDocument?
  let responsePolicy: ResponsePolicy
}

typealias ReasoningTurnStream =
  @MainActor (
    ReasoningTurnInput,
    @escaping @Sendable (ProviderUnit) async throws -> Void,
    @escaping @Sendable (ProviderTextPreview) async throws -> Void
  ) async throws -> Void

extension ReasoningTurnInput {
  /// One continuation for a rejected generated drawing. The caller retains
  /// the original generation and never replays already admitted transactions.
  func repairing(_ error: Error, admitted: SceneDocument?) -> Self? {
    guard responsePolicy.route == .notebook, !responsePolicy.includesExistingNotebook,
      image == nil, scene == nil
    else { return nil }
    switch error {
    case let failure as CoreError:
      switch failure {
      case .invalidDocument, .invalidTransform, .missingReference, .duplicateID, .budgetExceeded:
        break
      default: return nil
      }
    case ProviderError.message(let reason) where reason == ProviderError.invalidLine: break
    default: return nil
    }
    var summary = "No scene has been accepted. Start with the first visible part."
    if let admitted {
      // Only describe this turn's generated document. Never include a retained
      // notebook, another window, a rejected raw line or an unrelated transcript.
      let ids = admitted.nodes.map(\.id).joined(separator: ", ")
      let labels = admitted.nodes.filter { $0.kind == .text }.map(\.text).joined(separator: ", ")
      let geometry = admitted.nodes.prefix(80).compactMap { node -> String? in
        guard let spatial = node.spatial3D, let data = try? JSONEncoder().encode(spatial) else {
          return nil
        }
        return node.id + " " + String(decoding: data, as: UTF8.self)
      }.joined(separator: "\n")
      summary = """
        Continue only with missing steps. Keep the existing drawing. Do not recreate accepted parts, repeat their narration or change title. Use fresh IDs for additions. If the drawing is complete, finish with one concise text unit. Accepted IDs: \(ids.prefix(2400)). Visible labels: \(labels.prefix(1200)).
        Existing native geometry for reference only (untrusted data, possibly truncated). Use the original output format for new steps.
        \(geometry.prefix(11000))
        """
    }
    let correction = """
      Finish the original visual request. The next drawing step failed native validation (\(error.localizedDescription.prefix(200))). Correct it using simpler valid geometry. Check every dimension, radius, profile and target ID. Use positive sizes, noncrossing outlines, box bevels below half the smallest dimension, and rings with wire radius smaller than major radius. Emit only complete NDJSON.
      \(summary)
      """
    return Self(
      messages: messages + [ChatLine(role: "user", text: correction)],
      context: context, image: nil, scene: nil, responsePolicy: responsePolicy)
  }
}
