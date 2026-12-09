import Foundation

/// Only a trailing request for presentation style may be omitted. Preserve
/// case, numbers, negation and punctuation inside the actual task (field values
/// can be case sensitive). A partial suffix can keep work alive but never admit it.
enum VoiceGoal {
  static func clean(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      .trimmingCharacters(in: CharacterSet(charactersIn: " ?!"))
  }

  /// Keep building the local index during lead-in words. Save the two
  /// permitted speculative model requests for phrases with a subject.
  static func hasSubject(_ goal: String) -> Bool {
    let words = goal.lowercased().split { !$0.isLetter && !$0.isNumber }
    guard let last = words.last else { return false }
    let incomplete: Set<Substring> = [
      "a", "an", "the", "my", "to", "how", "do", "can", "could", "i", "you", "me",
      "please", "show", "guide", "through", "help", "open", "create", "make", "new",
      "find", "where", "is", "called", "named", "in", "on", "and", "with",
    ]
    return !incomplete.contains(last)
  }

  private static let endings: [String] = {
    var phrases = ["please", "step by step", "one step at a time", "please show me how",
      "on this screen", "on the current screen", "on this page", "from here"]
    for verb in ["guide me", "guide me through it", "walk me through it", "show me", "explain it"] {
      for pace in ["", " step by step", " one step at a time"] {
        phrases.append(verb + pace)
        phrases.append("please " + verb + pace)
      }
    }
    return phrases
  }()

  static func core(_ text: String, partial: Bool) -> String {
    let words = clean(text)
    for i in words.indices.suffix(64) where words[i] == " " {
      let tail = words[words.index(after: i)...].lowercased()
        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
      guard !tail.isEmpty,
        endings.contains(where: { partial ? $0.hasPrefix(tail) : $0 == tail })
      else { continue }
      let base = String(words[..<i]).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?"))
      if base.split(separator: " ").count >= 3 { return base }
    }
    return words
  }
}

/// A single private, cancellable provider stream. No UI, history, speech,
/// workflow or action authority is attached until the final transcript wins.
@MainActor final class EarlyVoiceGuidance {
  let goal: String
  let session: UUID
  var provider = CodexProvider()
  let channel = AsyncStream<ProviderUnit>.makeStream(bufferingPolicy: .bufferingOldest(8))
  var frame: ScreenEvidence?
  var routing: CodexRoutingSelection?
  var work: Task<Void, Never>?
  var submitted = false

  init(goal: String, session: UUID) {
    self.goal = goal
    self.session = session
  }

  private var cancelled = false

  func cancel() {
    guard !cancelled else { return }
    cancelled = true
    channel.continuation.finish()
    work?.cancel()
    let adapter = provider
    Task { await adapter.stop() }
  }

  func receive(_ selection: CodexRoutingSelection) { routing = selection }

  static func rebound(_ unit: ProviderUnit, from old: ScreenEvidence, to fresh: ScreenEvidence)
    async throws -> ProviderUnit
  {
    var copy = unit
    if let target = unit.target {
      copy.target = try await VoiceTargetRebind.verified(
        target: target, original: old, refreshed: fresh)
    }
    if let plan = unit.plan {
      var steps: [GuidancePlannedStep] = []
      for step in plan.prefix(GuidancePlannedStep.maximumCount) {
        let target = try await VoiceTargetRebind.verified(
          target: step.target, original: old, refreshed: fresh)
        steps.append(.init(condition: step.condition, target: target))
      }
      copy.plan = steps
    }
    return copy
  }
}

/// Once a field has been identified locally, model output can supply only
/// conditional next steps anchored to that same field. Never mount it twice.
@MainActor final class VoicePlanAnchor {
  private let field: ProviderTarget
  private let frame: ScreenEvidence
  private var matches = false

  init(field: ProviderTarget, frame: ScreenEvidence) {
    self.field = field
    self.frame = frame
  }

  func accepts(_ unit: ProviderUnit) -> Bool {
    if unit.type == "target" {
      matches = false
      guard let payload = unit.target, let target = try? frame.resolvingTarget(payload),
        target.advanceOn == "manual", target.awaitUser == true,
        let a = ScreenGuidancePolicy.targetRect(field, in: frame.screenRect),
        let b = ScreenGuidancePolicy.targetRect(target, in: frame.screenRect)
      else { return false }
      let overlap = a.intersection(b)
      let area = overlap.width * overlap.height
      matches = area > 0.7 * (a.width * a.height + b.width * b.height - area)
      return false
    }
    return matches && unit.type == "lookahead" && (unit.plan != nil || unit.route != nil)
  }
}
