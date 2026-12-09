import CoreGraphics
import Foundation

/// A narrow local grammar extracts a creation goal. It never supplies coordinates.
/// Every destination still needs fresh pixels, including the first one.
enum GuidanceFirstNavigation {
  private typealias Line = GuidanceNavigationIndex.Line
  private typealias Vision = GuidanceNavigationVerifier

  static func supports(_ prompt: String) -> Bool {
    Creation(prompt) != nil || literal(prompt) != nil
  }

  private static func literal(_ prompt: String) -> String? {
    guard prompt.utf8.count <= 256 else { return nil }
    var text = VoiceGoal.core(prompt, partial: false).lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
    for prefix in ["please ", "can you ", "could you ", "show me ", "tell me ", "how do i ",
      "how can i ", "how to ", "where do i ", "where can i "] where text.hasPrefix(prefix) {
      text.removeFirst(prefix.count)
    }
    guard let verb = ["open ", "find ", "click ", "go to ", "access ", "where is "]
      .first(where: { text.hasPrefix($0) }) else { return nil }
    text.removeFirst(verb.count)
    if text.hasPrefix("the ") { text.removeFirst(4) }
    if text.hasSuffix(" button") { text.removeLast(7) }
    let words = text.split(separator: " ")
    guard (2...60).contains(text.count), (1...4).contains(words.count),
      text.allSatisfy({ $0.isLetter || $0.isNumber || " -".contains($0) }),
      words.allSatisfy({ !["not", "or", "and", "except", "instead", "without"].contains($0) })
    else { return nil }
    return text
  }

  private struct Creation {
    let noun: String
    let value: String?
    let app: String?

    var collection: String {
      if noun.hasSuffix("y"), let prior = noun.dropLast().last, !"aeiou".contains(prior) {
        return String(noun.dropLast()) + "ies"
      }
      return noun + (["s", "x", "z", "ch", "sh"].contains(where: noun.hasSuffix) ? "es" : "s")
    }

    var sections: [String] { [collection, noun + " editor"] }
    var actions: [String] { ["new " + noun, "create " + noun, "create new " + noun] }

    init?(_ prompt: String) {
      guard prompt.utf8.count <= 512 else { return nil }
      var text = VoiceGoal.core(prompt, partial: false)
        .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
      // Remove presentation requests without swallowing arbitrary extra goals.
      for suffix in [
        "show one step at a time and check that it was saved", "check that it was saved",
        "and verify it was saved", "and save it", "in this workspace", "on this screen",
        "on this page", "from here", "here",
      ] where text.lowercased().hasSuffix(" " + suffix) {
        text.removeLast(suffix.count + 1)
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
      }
      // Match the whole utterance. Negation, alternatives and unsupported
      // qualifiers fall back to normal reasoning. Preserve case in field values.
      let pattern =
        #"^(?:(?:please|can you|could you|can u|tell me|show me|help me|guide me(?: through)?|walk me through|i want to|i need to|how (?:do i|can i|to)) )*"#
        + #"(?:create|creating|make|making|add|adding|start) (?:(?:a|an) )?(?:new )?"#
        + #"([\p{L}][\p{L}-]{1,30}(?: [\p{L}][\p{L}-]{1,30})?)"#
        + #"(?: (?:named|called) [“"]?([\p{L}\d][\p{L}\d _-]{0,79}?)[”"]?)?"#
        + #"(?: (?:in|on|using) (?:the )?([\p{L}\d-]{2,35})(?: dashboard)?)?$"#
      guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
        let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
      else { return nil }
      func part(_ n: Int) -> String? {
        Range(match.range(at: n), in: text).map { String(text[$0]) }
      }
      let blocked: Set<String> = [
        "and", "or", "but", "except", "without", "instead", "not", "never", "then", "only",
        "before", "after", "unless", "if", "with", "from", "for", "named", "called", "in", "on",
        "using", "password", "secret", "token", "credential", "key",
      ]
      guard let subject = part(1), [subject, part(2) ?? ""].allSatisfy({
        $0.lowercased().split(separator: " ").allSatisfy { !blocked.contains(String($0)) }
      }) else { return nil }
      noun = subject.lowercased()
      value = part(2)
      app = part(3)?.lowercased()
    }
  }

  /// Only labels and conditions cross pages. A missing value ends the chain at
  /// the field. The guide cannot infer what to enter or report completion.
  static func predictions(for prompt: String, first: ProviderTarget) -> [GuidanceRouteStep] {
    guard let goal = Creation(prompt), first.advanceOn == "click", let title = first.label else {
      return []
    }
    let label = Vision.key(title)
    var steps: [GuidanceRouteStep] = []
    if goal.sections.contains(label) {
      steps.append(.init(labels: goal.actions, entryValue: nil, previousValue: nil,
        landmarks: goal.sections))
    } else if !goal.actions.contains(label) { return [] }
    let names = [goal.noun + " name", "name", goal.noun + " title"]
    steps.append(.init(labels: names, entryValue: goal.value ?? "", previousValue: nil,
      landmarks: goal.actions))
    if let value = goal.value {
      steps.append(.init(labels: ["save " + goal.noun, "save", "create"], entryValue: nil,
        previousValue: value, landmarks: names))
    }
    return steps
  }

  static func target(for prompt: String, in frame: ScreenEvidence) async -> ProviderTarget? {
    let goal = Creation(prompt)
    let requested = literal(prompt)
    guard !Task.isCancelled, goal != nil || requested != nil,
      let index = await Vision.index(frame), !Task.isCancelled
    else { return nil }
    let lines = index.lines
    let w = CGFloat(frame.imageWidth), h = CGFloat(frame.imageHeight)
    if let app = goal?.app, Vision.key(frame.foregroundName) != app {
      // Browser tabs or page headers can identify the requested web app.
      guard lines.contains(where: {
        $0.confident && $0.box.midY < h * 0.2
          && $0.key.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init) == app
      }) else { return nil }
    }
    let actions = goal?.actions ?? []
    let direct = lines.contains { actions.contains($0.key) }
    let labels = direct ? actions : (goal?.sections ?? [requested].compactMap { $0 })
    let matches = lines.filter { labels.contains($0.key) }
    guard matches.count == 1, let label = matches.first, label.confident else { return nil }
    let scale = CGAffineTransform(scaleX: w, y: h)
    let center = CGPoint(x: label.box.midX, y: label.box.midY)
    let controls = frame.groundingCandidates.filter { $0.source == .accessibility }
    let possible = controls.filter { labels.contains(Vision.key($0.label)) && ($0.actionable || !$0.enabled) }
    func bounds(_ control: ScreenGroundingCandidate) -> CGRect {
      CGRect(x: control.x, y: control.y, width: control.width, height: control.height).applying(scale)
    }
    guard possible.count <= 1,
      !controls.contains(where: { !$0.enabled && bounds($0).contains(center) })
    else { return nil }

    let rect: CGRect
    if let control = possible.first {
      guard control.enabled, control.actionable, Vision.key(control.label) == label.key,
        bounds(control).contains(center), bounds(control).height <= label.box.height * 5,
        ["AXButton", "AXLink", "AXMenuButton", "AXTabButton", "AXPopUpButton", "AXRow"]
          .contains(control.role)
      else { return nil }
      rect = bounds(control)
    } else if let image = Vision.image(frame), let box = Vision.button(around: label.box, in: image),
      lines.filter({ box.intersects($0.box) }).count == 1
    {
      rect = box
    } else if !direct, let box = sidebar(label, among: lines, width: w) {
      rect = box
    } else { return nil }

    let normalized = rect.applying(scale.inverted())
    let target = ProviderTarget(
      x: normalized.minX, y: normalized.minY, width: normalized.width, height: normalized.height,
      instruction: "Click \(label.text).", label: label.text, shape: "roundedRectangle",
      advanceOn: "click", candidateID: possible.first?.id)
    guard !Task.isCancelled, ScreenGuidancePolicy.targetRect(target, in: frame.screenRect) != nil
    else { return nil }
    return try? frame.resolvingTarget(target)
  }

  /// Plain text is insufficient. A sidebar must have a regularly spaced stack
  /// of peers and a different row echoed as the larger current page heading.
  private static func sidebar(_ label: Line, among lines: [Line], width: CGFloat) -> CGRect? {
    let box = label.box, h = label.box.height
    guard h >= 9, box.maxX < width * 0.38 else { return nil }
    let rows = lines.filter {
      $0.confident && abs($0.box.minX - box.minX) <= h * 0.55
        && (0.72...1.35).contains($0.box.height / h)
        && $0.box.maxX < width * 0.40 && $0.key.count <= 40
    }.sorted { $0.box.midY < $1.box.midY }
    guard rows.count >= 3 else { return nil }
    for start in 0...(rows.count - 3) {
      let group = rows[start...(start + 2)]
      guard group.contains(where: { $0.key == label.key }) else { continue }
      let gap = rows[start + 1].box.midY - rows[start].box.midY
      let next = rows[start + 2].box.midY - rows[start + 1].box.midY
      guard (1.65...5).contains(gap / h), abs(next - gap) < gap * 0.2,
        group.contains(where: { peer in
          peer.key != label.key && lines.contains {
            $0.confident && $0.key == peer.key && $0.box.height >= h * 1.35
              && $0.box.minX > peer.box.maxX + h * 2 && abs($0.box.midY - peer.box.midY) < gap * 3
          }
        })
      else { continue }
      let padded = box.insetBy(dx: -h * 0.75, dy: -min(h * 0.55, (gap - h) / 2))
      if lines.filter({ padded.intersects($0.box) }).count == 1 { return padded }
    }
    return nil
  }
}
