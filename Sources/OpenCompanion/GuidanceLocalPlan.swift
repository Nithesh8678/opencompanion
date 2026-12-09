import Foundation

/// Short-lived, frame-bound conditional instructions. Only one instruction
/// can graduate to an ordinary, actionable mark per fresh capture.
struct GuidanceLocalPlan: Sendable {
  private struct Step: Sendable {
    let previous: ProviderTarget
    let condition: GuidanceCondition
    let next: ProviderTarget
  }

  private let original: ScreenEvidence
  private let steps: [Step]
  private var index = 0

  init?(
    source: ScreenEvidence, first: ProviderTarget, plan: [GuidancePlannedStep], goal: String
  ) {
    guard (1...GuidancePlannedStep.maximumCount).contains(plan.count),
      let firstBox = ScreenGuidancePolicy.targetRect(first, in: source.screenRect)
    else { return nil }
    var boxes = [firstBox]
    var previous = first
    var resolved: [Step] = []
    planning: for item in plan {
      switch item.condition {
      case .text(let value):
        // Never infer a private field value from surrounding page text.
        guard previous.advanceOn == "manual", previous.awaitUser == true,
          !value.isEmpty, value.utf8.count <= 160,
          goal.range(of: value, options: [.caseInsensitive]) != nil
        else { break planning }
      case .checked:
        guard previous.advanceOn == "click" else { break planning }
      }
      guard let next = try? source.resolvingTarget(item.target),
        next.advanceOn == "click" || (next.advanceOn == "manual" && next.awaitUser == true),
        let box = ScreenGuidancePolicy.targetRect(next, in: source.screenRect),
        box.width >= 8, box.height >= 8,
        !boxes.contains(where: { $0.intersects(box) })
      else { break planning }
      resolved.append(Step(previous: previous, condition: item.condition, next: next))
      previous = next
      boxes.append(box)
    }
    guard !resolved.isEmpty else { return nil }
    original = source
    steps = resolved
  }

  /// Never carry the next proposal onto an unrelated page. Recheck every
  /// preceding condition, including values edited since the previous action.
  private func verify(in frame: ScreenEvidence) async -> ProviderTarget? {
    let required = steps.prefix(index + 1)
    guard let target = try? ScreenTargetFreshness.localDestination(
      proposed: steps[index].next, changed: required.map(\.previous),
      original: original, refreshed: frame)
    else { return nil }
    for step in required {
      guard !Task.isCancelled, await GuidanceStateProof.matches(
        step.condition, previous: step.previous, original: original, refreshed: frame)
      else { return nil }
    }
    return target
  }

  /// A synchronous Vision call can outlive cancellation. Never hold the model
  /// fallback behind it. The detached verifier has no UI or workflow authority.
  func confirmed(in frame: ScreenEvidence) async -> ProviderTarget? {
    await Self.bounded { await verify(in: frame) }
  }

  static func bounded(_ verify: @escaping @Sendable () async -> ProviderTarget?) async -> ProviderTarget? {
    let (results, sink) = AsyncStream<ProviderTarget?>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let work = Task.detached(priority: .userInitiated) {
      _ = sink.yield(await verify())
    }
    let timeout = Task {
      do { try await Task.sleep(for: .milliseconds(540)) } catch { return }
      sink.yield(nil)
    }
    defer {
      sink.finish()
      work.cancel()
      timeout.cancel()
    }
    for await result in results { return Task.isCancelled ? nil : result }
    return nil
  }

  func following(_ target: ProviderTarget, on frame: ScreenEvidence) -> GuidanceLookahead? {
    guard index + 1 < steps.count else { return nil }
    var remaining = self
    remaining.index += 1
    return GuidanceLookahead(
      source: frame, previous: target, proposed: steps[remaining.index].next, plan: remaining)
  }
}

/// A literal request to locate a named control needs both its native action
/// and independently visible matching text. All semantic requests go to vision.
enum DirectGuidance {
  static func target(for prompt: String, in frame: ScreenEvidence) -> ProviderTarget? {
    let punctuation = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "?.!"))
    var query = prompt.trimmingCharacters(in: punctuation).lowercased()
    for lead in ["can you ", "could you ", "please ", "tell me ", "show me "] where query.hasPrefix(lead) {
      query.removeFirst(lead.count)
    }
    let navigation = ["open ", "find ", "locate ", "go to ", "access ", "view "]
    for lead in ["how do i ", "how can i ", "where can i ", "where do i ", "help me "]
      where query.hasPrefix(lead) {
      query.removeFirst(lead.count)
    }
    if query.hasPrefix("where ") && !query.hasPrefix("where is ") {
      query = "where is " + query.dropFirst(6)
    }
    for suffix in [" on this screen", " on the current screen", " on this page", " from here"]
      where query.hasSuffix(suffix) {
      query.removeLast(suffix.count)
    }
    // A creation request can point to an explicitly labelled New or Create
    // control. Never choose between competing controls or infer an icon.
    var creationNames: Set<String> = []
    for verb in ["create ", "start ", "make "] where query.hasPrefix(verb) {
      var noun = String(query.dropFirst(verb.count))
      for article in ["a ", "an ", "new "] where noun.hasPrefix(article) {
        noun.removeFirst(article.count)
      }
      guard !noun.isEmpty else { return nil }
      creationNames = ["new " + noun, "create " + noun, "create new " + noun]
      query = "click new " + noun
    }
    guard let prefix = (["where is ", "point to ", "highlight ", "click "] + navigation)
      .first(where: { query.hasPrefix($0) }) else { return nil }
    var name = query.dropFirst(prefix.count).trimmingCharacters(
      in: .whitespaces.union(CharacterSet(charactersIn: "“”\"")))
    if name.hasPrefix("the "), name.hasSuffix(" button"), name.count > 11 {
      name = String(name.dropFirst(4).dropLast(7)).trimmingCharacters(in: .whitespaces)
    }
    for article in ["the ", "my "] where name.hasPrefix(article) {
      name.removeFirst(article.count)
    }
    guard (2...64).contains(name.count), !name.contains("\n") else { return nil }
    let names = creationNames.isEmpty ? Set([name]) : creationNames
    let matching = frame.groundingCandidates.filter { names.contains($0.label.lowercased()) }
    let controls = matching.filter { $0.source == .accessibility && $0.actionable }
    guard controls.count == 1, let control = controls.first, control.enabled else { return nil }
    let box = CGRect(x: control.x, y: control.y, width: control.width, height: control.height)
    let labels = matching.filter { $0.source == .ocr }
    guard labels.count == 1, let label = labels.first, label.label.lowercased() == control.label.lowercased(),
      box.contains(CGPoint(x: label.x + label.width / 2, y: label.y + label.height / 2))
    else { return nil }
    let click = prefix == "click " || ["open ", "go to ", "access ", "view "].contains(prefix)
    let target = ProviderTarget(
      x: 0, y: 0, width: 0, height: 0,
      instruction: click ? "Click \(control.label)." : "Here’s \(control.label).",
      label: control.label, shape: "roundedRectangle", advanceOn: click ? "click" : "manual",
      candidateID: control.id)
    return try? frame.resolvingTarget(target)
  }
}
