import AppKit

@MainActor
protocol SpokenLauncher: AnyObject {
  var launchedURL: URL? { get }
  func update(_ text: String)
  func cancel()
  func resolve(_ text: String) async throws -> URL?
  func open(_ url: URL) async throws -> pid_t
}

extension VoiceAppLauncher: SpokenLauncher {}

protocol SpokenDesktop: Actor {
  func type(pid: pid_t, text: String) async throws -> String
  func search(pid: pid_t, query: String) async throws -> String
  func play(pid: pid_t, query: String) async throws -> String
  func select(pid: pid_t, label: String) async throws -> String
  func draft(pid: pid_t, recipient: String, body: String) async throws -> VoiceSendReview
  func discardReview(_ id: UUID) async
  func send(_ review: VoiceSendReview) async throws -> String
}

extension VoiceDesktopExecutor: SpokenDesktop {}

/// One physical hold owns its launch, final instruction and optional send review.
/// No model output, chat history or screen text can initiate an action.
@MainActor
final class VoiceActionSession {
  private let launcher: any SpokenLauncher
  private let desktop: any SpokenDesktop
  private let foreground: () -> pid_t?
  private let review: (@MainActor (VoiceSendReview) async -> Bool)?
  private let approveShortcut: ((String) -> Bool)?
  private let runShortcut: @MainActor (String) async throws -> String
  private var origin: pid_t?
  private var token: UUID?
  private var finishing = false
  private var work: Task<Void, Never>?
  private var dialog: NSAlert?
  var finished: ((String) -> Void)?
  var missingControl: ((String, pid_t) -> Void)?

  init(
    launcher: (any SpokenLauncher)? = nil,
    desktop: (any SpokenDesktop)? = nil,
    foreground: (() -> pid_t?)? = nil,
    approveShortcut: ((String) -> Bool)? = nil,
    runShortcut: (@MainActor (String) async throws -> String)? = nil,
    review: (@MainActor (VoiceSendReview) async -> Bool)? = nil
  ) {
    self.launcher = launcher ?? VoiceAppLauncher()
    self.desktop = desktop ?? VoiceDesktopExecutor()
    self.foreground = foreground ?? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    self.approveShortcut = approveShortcut
    self.runShortcut = runShortcut ?? { try await VoiceShortcutAction.run($0) }
    self.review = review
  }

  func begin() {
    cancel()
    origin = foreground()
    token = UUID()
  }

  func partial(_ text: String) {
    guard token != nil, !finishing else { return }
    launcher.update(text)
  }

  var launchedURL: URL? { launcher.launchedURL }

  func canResolve(_ text: String) async throws -> Bool {
    if VoiceActionIntent.hasExplicitOpen(text) { return try await launcher.resolve(text) != nil }
    return VoiceActionIntent.plan(text) != nil || VoiceShortcutAction.name(text) != nil
  }

  func released() { launcher.update("") }

  func cancel() {
    token = nil
    origin = nil
    finishing = false
    work?.cancel()
    work = nil
    launcher.cancel()
    if let dialog, NSApp.modalWindow === dialog.window { NSApp.abortModal() }
  }

  func finish(_ text: String, final: Bool) {
    guard let id = token, !finishing else { return }
    released()
    finishing = true
    work = Task { [weak self] in
      guard let self, self.token == id else { return }
      let outcome: String
      do { outcome = try await self.perform(text, final: final) } catch let missing
        as MissingVoiceControl
      {
        guard self.token == id, !Task.isCancelled else { return }
        if self.foreground() == missing.pid, let fallback = self.missingControl {
          self.cancel()
          fallback(text, missing.pid)
          return
        }
        outcome = missing.localizedDescription
      } catch {
        outcome = error.localizedDescription
      }
      guard self.token == id, !Task.isCancelled else { return }
      self.cancel()
      self.finished?(outcome)
    }
  }

  private func perform(_ text: String, final: Bool) async throws -> String {
    guard final else {
      return "Speech ended without a final transcript. Repeat the command before making changes."
    }
    if let name = VoiceShortcutAction.name(text) {
      guard launcher.launchedURL == nil else {
        return "The instruction changed. Repeat the command."
      }
      guard approveShortcut?(name) ?? confirmShortcut(name) else { return "Shortcut cancelled." }
      try Task.checkCancellation()
      return try await runShortcut(name)
    }
    guard let plan = VoiceActionIntent.plan(text), let intent = plan.last else {
      return
        "Try open, type, search, play, message or run shortcut. Ask for step-by-step help if you want guidance."
    }
    let pid: pid_t
    if VoiceActionIntent.hasExplicitOpen(text) {
      guard let url = try await launcher.resolve(text) else {
        return "I couldn’t identify one installed app. Say its full name."
      }
      try Task.checkCancellation()
      guard launcher.launchedURL == nil || launcher.launchedURL == url else {
        return "The app name changed while you spoke. Repeat the command to continue."
      }
      pid = try await launcher.open(url)
    } else {
      guard launcher.launchedURL == nil, let original = origin, original == foreground() else {
        return "The active app changed. Bring the intended app forward and try again."
      }
      launcher.cancel()
      pid = original
    }
    try Task.checkCancellation()
    guard pid == foreground(), pid != ProcessInfo.processInfo.processIdentifier else {
      return "Bring the intended app forward and try again."
    }
    for step in plan.dropLast() {
      guard case .select(let label) = step, foreground() == pid else {
        return "The next tab could not be verified. I stopped."
      }
      try Task.checkCancellation()
      _ = try await desktop.select(pid: pid, label: label)
    }
    try Task.checkCancellation()
    guard foreground() == pid else { return "The active app changed. I stopped." }
    return try await execute(intent, pid: pid)
  }

  func execute(_ intent: VoiceActionIntent, pid: pid_t) async throws -> String {
    try Task.checkCancellation()
    guard foreground() == pid else { throw VoiceDesktopFailure("The active app changed.") }
    switch intent {
    case .open: return "Opened the app."
    case .type(let text): return try await desktop.type(pid: pid, text: text)
    case .search(let query): return try await desktop.search(pid: pid, query: query)
    case .select(let label): return try await desktop.select(pid: pid, label: label)
    case .play(let query): return try await desktop.play(pid: pid, query: query)
    case .message(let recipient, let body):
      let draft = try await desktop.draft(pid: pid, recipient: recipient, body: body)
      defer { Task { [desktop] in await desktop.discardReview(draft.id) } }
      try Task.checkCancellation()
      guard draft.pid == pid, draft.recipient == recipient, draft.body.utf8.elementsEqual(body.utf8)
      else {
        return "Draft changed. Review it in the app."
      }
      let approved: Bool
      if let review { approved = await review(draft) } else { approved = try await confirm(draft) }
      try Task.checkCancellation()
      guard approved else { return "Message left as a draft." }
      guard foreground() == pid else { return "The app changed. Check the draft before sending." }
      return try await desktop.send(draft)
    }
  }

  private func confirmShortcut(_ name: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Run “\(name)” in Shortcuts?"
    alert.informativeText =
      "Only run a shortcut you know and trust. It can change files, send messages or perform other actions without further review. Stopping may leave changes in place."
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Run Shortcut")
    dialog = alert
    defer { dialog = nil }
    NSApp.activate()
    return alert.runModal() == .alertSecondButtonReturn
  }

  private func confirm(_ draft: VoiceSendReview) async throws -> Bool {
    guard let app = NSRunningApplication(processIdentifier: draft.pid), foreground() == draft.pid
    else { return false }
    let alert = NSAlert()
    alert.messageText = "Send in \(app.localizedName ?? "this app")?"
    alert.informativeText = "Check the recipient and message. Cancel leaves the draft in the app."
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 160))
    scroll.hasVerticalScroller = true
    let text = NSTextView(frame: scroll.bounds)
    text.isEditable = false
    text.isVerticallyResizable = true
    text.textContainer?.widthTracksTextView = true
    text.font = .systemFont(ofSize: 14)
    text.string = "To \(draft.recipient)\n\n\(draft.body)"
    scroll.documentView = text
    alert.accessoryView = scroll
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Send")
    dialog = alert
    NSApp.activate()
    let result = alert.runModal()
    dialog = nil
    try Task.checkCancellation()
    guard result == .alertSecondButtonReturn, !app.isTerminated else { return false }
    guard app.activate(options: []) else { return false }
    for _ in 0..<24 {
      if foreground() == draft.pid { return true }
      try await Task.sleep(for: .milliseconds(25))
    }
    return false
  }
}
