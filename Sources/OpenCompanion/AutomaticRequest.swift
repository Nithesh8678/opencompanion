import Foundation

/// Preserve explicit privacy and teaching requests before considering automation.
/// Unfamiliar phrasing goes to the reasoning model with text alone.
enum AutomaticRequest: Equatable {
  case ordinary, guide, local, interpret, restricted

  /// An explicit reference to the visible workspace lets one multimodal turn
  /// decide intent and the first target together. It never grants action authority.
  static func referencesWorkspace(_ text: String) -> Bool {
    text.range(
      of: #"\b(this|current|here|on screen|in front of me)\b"#,
      options: [.regularExpression, .caseInsensitive]) != nil
      && text.range(
        of:
          #"\b(screen|window|page|app|form|project|dashboard|document|tab|button|field|table|file|folder|menu|workspace|settings|dialog|panel|spreadsheet|browser|editor|website)\b"#,
        options: [.regularExpression, .caseInsensitive]) != nil
  }

  static func route(_ text: String, policy: ResponsePolicy) -> Self {
    let words = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    func matches(_ pattern: String) -> Bool {
      words.range(of: pattern, options: .regularExpression) != nil
    }
    guard !words.isEmpty, policy.permitsScreenEvidence, !ResponsePolicy.isExplicitTextOnly(text),
      policy.route != .picture, policy.route != .notebook
    else { return .ordinary }
    if matches(
      #"\b(how (do|can|would|should|to)|show me how|guide me|walk me through|teach me|where (is|are|can|do)|point (at|to)|highlight|tell me how)\b"#
    ) {
      return policy.route == .screenGuidance
        || matches(
          #"\b(screen|window|page|button|click|tab|app|sidebar|dashboard|menu|profile|table|chat|settings)\b"#
        ) ? .guide : .ordinary
    }
    if matches(
      #"\b(don['’]?t|do not|never|just explain|only explain|without (clicking|acting)|hypothetically|pretend|cancel|stop)\b"#
    ) {
      return .ordinary
    }
    if matches(
      #"\b(delete|erase|uninstall|trash|wipe|empty the bin|run (a |the )?(script|command)|terminal|change permissions|grant access|bypass|disable security)\b"#
    ) {
      return .restricted
    }
    if VoiceShortcutAction.name(text) != nil { return .local }
    if VoiceActionIntent.plan(text) != nil,
      !matches(
        #"\b(and then|then|and also|after that)\s+(save|create|make|change|open|send|click|press|add|export|share|turn|set)\b"#
      )
    {
      return .local
    }
    if matches(#"^(hi|hey|hello|thanks|thank you|good (morning|evening))[.!? ]*$"#)
      || matches(
        #"^(what (is|are|does)|who (is|was)|why |explain |define |describe |tell me about |summarize |write (a |an )?(poem|story|essay))"#
      )
    {
      return .ordinary
    }
    return .interpret
  }
}

/// A partial transcript can prepare a text decision. Only an identical final
/// utterance can reuse it. The model has no executor or screen during this phase.
@MainActor
final class AutomaticPreparation {
  let planner: DynamicPlanner
  private let warm: Task<Void, Never>
  private var preview: (String, Task<DynamicDecision, Error>)?
  private var attempts = 0
  init(_ planner: DynamicPlanner, prepared: Task<Void, Never>? = nil) {
    self.planner = planner
    warm = prepared ?? Task { try? await planner.prepare() }
  }
  func ready() async { await warm.value }
  func consider(_ text: String?, missingApp: String? = nil) {
    if preview?.0 == text { return }
    preview?.1.cancel()
    preview = nil
    guard let text, missingApp != nil || text.split(separator: " ").count >= 4, attempts < 2 else {
      return
    }
    preview = (
      text,
      Task { [weak self, planner, warm] in
        try await Task.sleep(for: .milliseconds(260))
        if let missingApp {
          // Only resolve a web destination speculatively when the Mac has no matching app.
          let installed = try await VoiceAppLauncher().installedApplication(named: missingApp)
          guard installed == nil else { throw CancellationError() }
        }
        await warm.value
        try Task.checkCancellation()
        self?.attempts += 1
        return try await planner.decide(task: text, app: "", history: [], screen: nil, controls: "")
      }
    )
  }
  func initial(_ text: String, permitPreview: Bool) async throws -> DynamicDecision {
    if permitPreview, let (original, task) = preview, original == text,
      let result = try? await task.value
    {
      return result
    }
    preview?.1.cancel()
    preview = nil
    await warm.value
    try Task.checkCancellation()
    return try await planner.decide(task: text, app: "", history: [], screen: nil, controls: "")
  }
  func cancel() {
    warm.cancel()
    preview?.1.cancel()
    preview = nil
    Task { [planner] in await planner.close() }
  }
}
