import CompanionCore
import Foundation

/// Original local illustrations can serve a standard overview immediately.
/// Extra constraints, source material, edits and other formats stay with the provider.
enum IllustratedLesson: Sendable {
  case monarch

  static func match(
    history: [ChatLine], policy: ResponsePolicy, context: String, hasImage: Bool
  ) -> Self? {
    guard policy.allowsNotebook, !policy.includesExistingNotebook,
      policy.requiredVisual != .diagram2D, context.isEmpty, !hasImage,
      let request = history.last, request.role == "user"
    else { return nil }
    let words = tokens(request.text)
    guard !words.isEmpty else { return nil }
    if standardMonarchTopic(words) { return .monarch }
    let references: Set<String> = [
      "now", "please", "can", "could", "would", "you", "in", "3d", "make", "show", "generate",
      "create", "render", "it", "that", "this", "me", "as", "a", "model", "of", "visually",
      "explain", "visualize", "visualise", "instead", "the", "same", "thing",
    ]
    guard policy.requiredVisual == .spatial3D, words.isSubset(of: references),
      let previous = history.dropLast().last(where: { $0.role == "user" }),
      standardMonarchTopic(tokens(previous.text))
    else { return nil }
    return .monarch
  }

  private static func tokens(_ text: String) -> Set<String> {
    guard text.utf8.count <= 320, !text.contains(where: { "“”\"‘’`".contains($0) }) else {
      return []
    }
    return Set(
      SpokenDimensions.normalize(
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)))
  }

  private static func standardMonarchTopic(_ words: Set<String>) -> Bool {
    let overview: Set<String> = [
      "a", "an", "the", "of", "for", "to", "with", "about", "how", "what", "is", "are", "does",
      "its", "it", "me", "you", "can", "could", "would", "i", "want", "need", "please", "now",
      "show", "explain", "teach", "tell", "create", "make", "generate", "build", "render", "give",
      "visualize", "visualise", "illustrate", "visual", "visually", "representation", "model",
      "lesson", "explanation", "in", "as", "3d", "step", "by", "stages", "four", "through",
      "walk", "butterfly", "butterflies", "s", "monarch", "life", "cycle", "lifecycle",
      "metamorphosis", "complete", "works", "work", "happen", "happens", "detailed",
    ]
    return !words.isDisjoint(with: ["butterfly", "butterflies"])
      && (words.contains("lifecycle") || words.contains("metamorphosis")
        || words.isSuperset(of: ["life", "cycle"]))
      && words.isSubset(of: overview)
  }

  /// Feed the same checked transactions as a streamed explanation. Send only
  /// new geometry so replay, undo and revision ownership stay identical.
  nonisolated func stream(_ emit: @Sendable (ProviderUnit) async throws -> Void) async throws {
    try Task.checkCancellation()
    let stages: [MonarchLesson.Stage]
    switch self {
    case .monarch: stages = try MonarchLesson.stages()
    }
    var previous: [SceneNode] = []
    for stage in stages {
      try Task.checkCancellation()
      guard stage.document.nodes.starts(with: previous), stage.document.nodes.count > previous.count
      else {
        throw ProviderError.message("The illustration could not be assembled in order.")
      }
      let additions = Array(stage.document.nodes.dropFirst(previous.count))
      try await emit(
        ProviderUnit(
          type: "scene", title: stage.document.title, nodes: additions,
          narration: stage.narration, focusID: stage.focusID))
      previous = stage.document.nodes
      await Task.yield()
    }
  }
}
