import AppKit
import ImageIO

enum DynamicOutcome: Equatable {
  case finished(String)
  case chat, guide
}

protocol TaskDeciding: Sendable {
  func decide(
    task: String, app: String, history: [String], screen: ScreenEvidence?, controls: String
  ) async throws -> DynamicDecision
}
extension DynamicPlanner: TaskDeciding {}

protocol TaskDesktop: Actor {
  func captureBounds(pid: pid_t) throws -> CGRect
  func observe(pid: pid_t) throws -> DynamicFrame
  func perform(_ action: DynamicAction, in frame: DynamicFrame, approved: Bool) throws -> String
  func cancel()
}
extension DynamicDesktop: TaskDesktop {}

/// Compare a small luminance sample so a blinking caret need not invalidate an
/// entire decision. This is an additional check. AX identity is always revalidated.
enum TaskPixels {
  static func similar(_ a: Data, _ b: Data) -> Bool {
    if a == b { return true }
    func sample(_ data: Data) -> [UInt8]? {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let image = CGImageSourceCreateThumbnailAtIndex(
          source, 0,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
          ] as CFDictionary)
      else { return nil }
      var result = [UInt8](repeating: 0, count: 96 * 64)
      return result.withUnsafeMutableBytes { bytes -> Bool in
        guard
          let context = CGContext(
            data: bytes.baseAddress, width: 96, height: 64, bitsPerComponent: 8,
            bytesPerRow: 96, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 96, height: 64))
        return true
      } ? result : nil
    }
    guard let x = sample(a), let y = sample(b) else { return false }
    return zip(x, y).lazy.filter { abs(Int($0.0) - Int($0.1)) > 20 }.prefix(18).count < 18
  }
}

@MainActor
final class DynamicTaskRunner {
  typealias Capture = @MainActor (pid_t, CGRect) async throws -> ScreenEvidence
  private let planner: any TaskDeciding
  private let desktop: any TaskDesktop
  private let capture: Capture
  private let allowedPID: pid_t?
  private let foreground: () -> pid_t?
  private let voice = VoiceActionSession()
  private let launcher: VoiceAppLauncher
  private var dialog: NSAlert?
  private var cancelled = false
  private(set) var verifiedCompletion = false
  var status: ((String) -> Void)?
  var point: ((CGRect) -> Void)?

  init(
    planner: any TaskDeciding, capture: @escaping Capture, allowedPID: pid_t? = nil,
    desktop: (any TaskDesktop)? = nil, foreground: (() -> pid_t?)? = nil,
    launcher: VoiceAppLauncher? = nil
  ) {
    self.launcher = launcher ?? VoiceAppLauncher()
    self.planner = planner
    self.capture = capture
    self.allowedPID = allowedPID
    self.desktop = desktop ?? DynamicDesktop()
    self.foreground = foreground ?? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
  }

  func cancel() {
    discardPreview()
    cancelled = true
    voice.cancel()
    launcher.cancel()
    if let dialog, NSApp.modalWindow === dialog.window { NSApp.abortModal() }
    Task { [desktop] in await desktop.cancel() }
  }

  private func check(_ pid: pid_t?) throws {
    try Task.checkCancellation()
    guard !cancelled else { throw CancellationError() }
    if let pid {
      guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
        allowedPID == nil || allowedPID == pid, foreground() == pid
      else {
        throw VoiceDesktopFailure(
          "The foreground app changed. I stopped before taking another step.")
      }
      if allowedPID == nil, let app = NSRunningApplication(processIdentifier: pid),
        Self.restricted(app.bundleURL?.deletingPathExtension().lastPathComponent ?? "")
      {
        throw VoiceDesktopFailure(
          "I can’t operate this sensitive app. Complete this step yourself.")
      }
    }
  }

  private static func restricted(_ name: String) -> Bool {
    name.range(
      of:
        #"terminal|iterm|wezterm|ghostty|script editor|automator|shortcuts|keychain|password|system settings|activity monitor|disk utility|console|securityagent|wallet|alacritty|warp|kitty"#,
      options: [.regularExpression, .caseInsensitive]) != nil
  }

  private func approve(_ description: String, pid: pid_t?) async throws -> Bool {
    guard allowedPID == nil else {
      throw VoiceDesktopFailure("Practice runs cannot approve actions.")
    }
    try check(pid)
    let app = pid.flatMap { NSRunningApplication(processIdentifier: $0) }
    let alert = NSAlert()
    alert.messageText = "Allow this step?"
    alert.informativeText = description
    alert.addButton(withTitle: "Stop")
    alert.addButton(withTitle: "Continue")
    dialog = alert
    NSApp.activate()
    let result = alert.runModal()
    dialog = nil
    guard result == .alertSecondButtonReturn else { return false }
    try Task.checkCancellation()
    guard !cancelled else { throw CancellationError() }
    if let app {
      guard !app.isTerminated, app.activate(options: []) else { return false }
      for _ in 0..<30 {
        if foreground() == pid { break }
        try await Task.sleep(for: .milliseconds(20))
      }
    }
    try check(pid)
    return true
  }

  private func describe(_ frame: DynamicFrame) -> String {
    let rows: [[String: Any]] = frame.controls.prefix(180).map { c in
      [
        "id": c.id, "role": c.role, "label": String(c.label.prefix(140)),
        "press": c.canPress, "fill": c.canFill, "scroll": c.canScroll, "selected": c.selected,
        "xywh": [
          c.bounds.minX - frame.windowBounds.minX, c.bounds.minY - frame.windowBounds.minY,
          c.bounds.width, c.bounds.height,
        ].map { Int($0.rounded()) },
      ]
    }
    guard let data = try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
    else { return "[]" }
    return String(decoding: data, as: UTF8.self)
  }

  /// Predictions can save a round trip only after a new control appears on a changed page.
  /// Never borrow an old id, approve an effect, or manufacture a field value.
  private struct Hint {
    let label: String
    let text: String?
    let previous: DynamicFrame
    let image: Data
    let finalField: Bool
    func resolve(_ frame: DynamicFrame, screen: ScreenEvidence, goal: String) -> DynamicDecision? {
      let key = VoiceControl.key(label)
      let matches = frame.controls.filter { VoiceControl.key($0.label) == key }
      guard previous.pid == frame.pid, image != screen.image, matches.count == 1,
        !previous.controls.contains(where: { VoiceControl.key($0.label) == key }),
        let control = matches.first
      else { return nil }
      let action: DynamicAction
      if let text {
        guard goal.contains(text) else { return nil }
        action = .fill(control.id, text)
      } else {
        action = .press(control.id)
      }
      guard !frame.requiresApproval(action), (try? frame.validate(action, approved: false)) != nil
      else { return nil }
      if let text { return finalField ? .fillFinal(control.id, text) : .fill(control.id, text) }
      return .press(control.id)
    }
  }

  private static func uniqueSearch(_ frame: DynamicFrame) -> Int? {
    let candidates = frame.controls.filter {
      $0.canFill && $0.role == "AXTextField" && VoiceControl.key($0.label) == "search"
    }
    guard candidates.count == 1 else { return nil }
    return candidates.first?.id
  }

  /// Results often appear while ScreenCaptureKit is taking a screenshot.
  /// Bind controls after the pixels arrive, keeping the same native window
  /// and geometry throughout. Dispatch still requires a fresh visual check.
  private func observe(_ pid: pid_t) async throws -> (DynamicFrame, ScreenEvidence) {
    try check(pid)
    let bounds = try await desktop.captureBounds(pid: pid)
    try check(pid)
    let screen = try await capture(pid, bounds)
    try check(pid)
    guard screen.foregroundPID == pid, screen.windowID != nil, !screen.image.isEmpty else {
      throw VoiceDesktopFailure("I couldn’t verify the focused window.")
    }
    let frame = try await desktop.observe(pid: pid)
    try check(pid)
    guard frame.pid == pid, frame.windowBounds == bounds else {
      throw VoiceDesktopFailure("The focused window moved during capture.")
    }
    return (frame, screen)
  }

  private func fresh(_ previous: ScreenEvidence, frame: DynamicFrame) async throws -> Bool {
    try check(frame.pid)
    let next = try await capture(frame.pid, frame.windowBounds)
    try check(frame.pid)
    guard next.foregroundPID == frame.pid, next.windowID == previous.windowID,
      next.screenRect == previous.screenRect
    else { return false }
    return await Task.detached(priority: .userInitiated) {
      TaskPixels.similar(previous.image, next.image)
    }.value
  }

  private struct Draft {
    let frame: DynamicFrame
    let screen: ScreenEvidence
    let step: DynamicDecision
  }
  private var preview: (goal: String, pid: pid_t, work: Task<Draft, Error>)?
  private var previewAttempts = 0

  func discardPreview() {
    preview?.work.cancel()
    preview = nil
  }

  /// The speculative task can only observe and reason. A matching final turn
  /// still goes through the same pixel, identity, approval and cancellation gates.
  func prepare(goal: String, pid: pid_t, ready: @escaping @MainActor () async -> Void) {
    if preview?.goal == goal && preview?.pid == pid { return }
    discardPreview()
    guard previewAttempts < 2 else { return }
    let work = Task { [weak self] () throws -> Draft in
      try await Task.sleep(for: .milliseconds(220))
      await ready()
      guard let self else { throw CancellationError() }
      try self.check(pid)
      self.previewAttempts += 1
      let (frame, screen) = try await self.observe(pid)
      let step = try await self.planner.decide(
        task: goal, app: screen.foregroundName, history: [], screen: screen,
        controls: self.describe(frame))
      try self.check(pid)
      return Draft(frame: frame, screen: screen, step: step)
    }
    preview = (goal, pid, work)
  }

  func run(goal: String, origin: pid_t?, initial: DynamicDecision? = nil, afterLookup: Bool = false)
    async throws
    -> DynamicOutcome
  {
    defer { cancel() }
    var pid = origin
    var history: [String] =
      afterLookup
      ? [
        "The intended app is already open. Native lookup missed. Search may already be populated. Use visible control IDs and never repeat play. Do not repeat the app launch or assume the goal is complete."
      ] : []
    var nativeLookupMissed = afterLookup
    var redirectedPlayback = false
    var requestedNewDecision = false
    var enteredMediaSearch = false
    var refreshResultsOnMiss = false
    var playedRow: (window: UInt32?, bounds: CGRect)?
    var dispatchedPlay = false
    let media: VoiceMediaRequest?
    if case .play(let query) = VoiceActionIntent.plan(goal)?.last {
      media = VoiceMediaRequest(query)
    } else {
      media = nil
    }
    var website: WebDestination?
    var decision = initial
    var prepared: Draft?
    if initial == .inspect, let preview, preview.goal == goal, preview.pid == origin {
      prepared = try? await preview.work.value
    }
    discardPreview()
    var hint: Hint?
    var seen = Set<String>()
    var waits = 0
    var changes = 0
    var observedAction = false
    let deadline = ContinuousClock.now + .seconds(180)
    if decision == nil {
      status?("Understanding your request")
      decision = try await planner.decide(
        task: goal, app: "", history: [], screen: nil, controls: "")
    }
    for _ in 0..<24 {
      guard ContinuousClock.now < deadline else {
        throw VoiceDesktopFailure("The task timed out. Check the last visible step.")
      }
      try check(nil)
      var observation: (DynamicFrame, ScreenEvidence)?
      if let draft = prepared {
        prepared = nil
        try check(draft.frame.pid)
        switch draft.step {
        case .press, .pressThen, .pressToFill, .fill, .fillFinal, .scroll, .done:
          observation = (draft.frame, draft.screen)
          decision = draft.step
        default:
          if try await fresh(draft.screen, frame: draft.frame) {
            observation = (draft.frame, draft.screen)
            decision = draft.step
          } else {
            decision = .inspect
          }
        }
      }
      if decision == nil || decision == .inspect {
        guard let target = pid else {
          throw VoiceDesktopFailure("Bring the app you want me to use to the front.")
        }
        try check(target)
        if let website {
          try await launcher.waitForWebsite(website, pid: target)
          try check(target)
        }
        status?("Checking the current window")
        let (frame, screen) = try await observe(target)
        if let website { try await launcher.waitForWebsite(website, pid: target) }
        observation = (frame, screen)
        if let playedRow, screen.windowID == playedRow.window,
          let id = await DynamicMediaProof.target(
            goal: goal, frame: frame, screen: screen, playing: true),
          frame.controls.first(where: { $0.id == id })?.bounds == playedRow.bounds,
          try await fresh(screen, frame: frame)
        {
          if let website { try await launcher.waitForWebsite(website, pid: target) }
          try check(target)
          verifiedCompletion = true
          return .finished("The requested title and artist now show Pause.")
        }
        // A fresh row match can skip a model turn. Never infer playback from
        // the click or repeat it while waiting for the player to change state.
        if media != nil, !dispatchedPlay, nativeLookupMissed || website != nil,
          let id = await DynamicMediaProof.target(goal: goal, frame: frame, screen: screen)
        {
          decision = .press(id)
          if allowedPID != nil { print("Verified media row locally") }
        } else if refreshResultsOnMiss {
          // A search may expose result controls before their labels have
          // finished painting. Give the local matcher one new frame before
          // paying for inference. This branch never repeats the field edit.
          refreshResultsOnMiss = false
          hint = nil
          try await Task.sleep(for: .milliseconds(55))
          continue
        } else if enteredMediaSearch, !dispatchedPlay, let media,
          let id = Self.uniqueSearch(frame), goal.localizedCaseInsensitiveContains(media.title)
        {
          decision = .fill(id, media.title)
          enteredMediaSearch = false
        } else if let next = hint?.resolve(frame, screen: screen, goal: goal) {
          decision = next
        } else {
          do {
            decision = try await planner.decide(
              task: goal, app: screen.foregroundName, history: history,
              screen: screen, controls: describe(frame))
          } catch is InvalidTaskDecision where !requestedNewDecision {
            // No effect was dispatched. Discard the proposal, including any
            // stale IDs, and allow one new decision on a new observation.
            requestedNewDecision = true
            hint = nil
            history.append(
              "No action was taken on the previous proposal. Return exactly one valid decision for this fresh screen."
            )
            continue
          }
        }
        hint = nil
        try check(target)
      }
      guard let step = decision else { throw VoiceDesktopFailure("No next step was returned.") }
      decision = nil
      try check(nil)
      guard ContinuousClock.now < deadline else { throw VoiceDesktopFailure("This step expired.") }
      if dispatchedPlay {
        switch step {
        case .done, .wait, .blocked: break
        default:
          throw VoiceDesktopFailure(
            "I pressed Play once. I couldn’t confirm playback, so I stopped.")
        }
      }
      switch step {
      case .chat, .guide:
        guard history.isEmpty else {
          return .finished("I stopped after the last action. Check the current window.")
        }
        return step == .chat ? .chat : .guide
      case .blocked(let reason): return .finished(reason)
      case .inspect: throw VoiceDesktopFailure("I couldn’t identify the next control.")
      case .wait:
        waits += 1
        guard waits <= 3 else {
          throw VoiceDesktopFailure("The expected change didn’t appear. I stopped.")
        }
        try await Task.sleep(for: .milliseconds(220))
      case .open(let name, let homepage):
        guard allowedPID == nil, !Self.restricted(name),
          seen.insert("app " + name.lowercased()).inserted
        else {
          throw VoiceDesktopFailure("I couldn’t safely switch to that app.")
        }
        guard !nativeLookupMissed else {
          throw VoiceDesktopFailure("I couldn't find the requested control in the current app.")
        }
        launcher.cancel()
        let explicitWeb = VoiceActionIntent.prefersWebsite(goal)
        let installed = explicitWeb ? nil : try await launcher.installedApplication(named: name)
        let launchOnly = VoiceActionIntent.parse(goal) == .open
        if installed == nil {
          let destination = try WebDestination(name: name, homepage: homepage, goal: goal)
          if destination.requiresReview || !history.isEmpty {
            guard
              try await approve(
                "Open " + destination.url.absoluteString + " in your default browser?", pid: pid)
            else { return .finished("Stopped before opening the website.") }
          }
          try check(nil)
          status?("Opening " + destination.url.absoluteString)
          let browser = try await launcher.openWebsite(
            destination, explicitlyRequested: explicitWeb)
          try check(browser)
          TaskWebsite.remember(name: name, destination: destination)
          if launchOnly {
            return .finished(
              "Requested " + destination.url.absoluteString + " in your default browser.")
          }
          website = destination
          pid = browser
          history.append(
            "Opened the requested website in the browser. Use visible control IDs for each step, including finding and playing media. Do not use the native play operation."
          )
          continue
        }
        guard let url = installed, !Self.restricted(url.lastPathComponent) else {
          throw VoiceDesktopFailure("I couldn’t safely open that app.")
        }
        if !history.isEmpty || goal.range(of: name, options: .caseInsensitive) == nil {
          guard
            try await approve(
              "Open " + url.deletingPathExtension().lastPathComponent
                + " and inspect its window for this request?", pid: pid)
          else { return .finished("Stopped before opening the app.") }
        }
        try check(nil)
        status?("Opening " + name)
        pid = try await launcher.open(url)
        website = nil
        if launchOnly { return .finished("Opened the app.") }
        history.append("Opened " + name + ". Check its current state.")
      case .message(let recipient, let body):
        guard website == nil else {
          throw VoiceDesktopFailure(
            "Verify the conversation in the browser and send the message yourself.")
        }
        guard allowedPID == nil, let target = pid else {
          throw VoiceDesktopFailure("No message destination is available.")
        }
        try check(target)
        guard
          try await approve(
            "Prepare a draft for " + recipient + "?\n\n" + body
              + "\n\nSending requires separate review.", pid: target)
        else { return .finished("Stopped before drafting.") }
        return .finished(
          try await voice.execute(.message(recipient: recipient, body: body), pid: target))
      case .play(let query):
        if nativeLookupMissed || website != nil {
          guard !redirectedPlayback else {
            throw VoiceDesktopFailure("I couldn't identify a matching Play control on this screen.")
          }
          redirectedPlayback = true
          history.append(
            "Native playback lookup already failed. Do not return play. Choose a visible control ID for press or fill, or explain what is missing."
          )
          continue
        }
        guard allowedPID == nil, let target = pid else {
          throw VoiceDesktopFailure("No player is available.")
        }
        try check(target)
        do {
          return .finished(try await voice.execute(.play(query), pid: target))
        } catch let missing as MissingVoiceControl {
          guard missing.pid == target else { throw missing }
          try check(target)
          nativeLookupMissed = true
          history.append(
            "Native playback lookup missed before pressing Play. Search may already be populated. Inspect the current screen and use control IDs. Do not return play."
          )
        }
      case .done(let proof):
        guard let (frame, screen) = observation else {
          throw VoiceDesktopFailure("Completion requires a fresh window check.")
        }
        guard try await fresh(screen, frame: frame) else {
          changes += 1
          guard changes <= 3 else {
            throw VoiceDesktopFailure("The window kept changing. I couldn’t confirm completion.")
          }
          continue
        }
        try check(frame.pid)
        if let website { try await launcher.waitForWebsite(website, pid: frame.pid) }
        verifiedCompletion = true
        return .finished(proof)
      case .press, .pressThen, .pressToFill, .fill, .fillFinal, .scroll:
        guard let (frame, screen) = observation else {
          throw VoiceDesktopFailure("An action needs current window evidence.")
        }
        let action: DynamicAction
        switch step {
        case .press(let id), .pressThen(let id, _, _), .pressToFill(let id, _, _):
          action = .press(id)
        case .fill(let id, let value), .fillFinal(let id, let value): action = .fill(id, value)
        case .scroll(let id, let down): action = .scroll(id, down: down)
        default: throw VoiceDesktopFailure("Unsupported step.")
        }
        let control = try frame.validate(action, approved: true)
        let label = VoiceControl.key(control.label)
        let isPlay = label == "play" || label.hasPrefix("play ")
        let description: String
        switch action {
        case .press: description = "Press “" + control.label + "”"
        case .fill(_, let value): description = "Enter “" + value + "” in “" + control.label + "”"
        case .scroll(_, let down): description = down ? "Scroll down" : "Scroll up"
        }
        let key = "\(frame.pid) \(screen.windowID ?? 0) \(control.bounds) \(description)"
        if !control.canScroll && seen.contains(key) {
          throw VoiceDesktopFailure(
            "The same step came back without verified progress. I stopped before repeating it.")
        }
        var review = frame.requiresApproval(action)
        if case .fill(_, let value) = action,
          goal.range(of: value, options: .caseInsensitive) == nil
        {
          review = true
        }
        if review {
          guard
            try await approve(description + " in " + screen.foregroundName + "?", pid: frame.pid)
          else { return .finished("Stopped before the next step.") }
        }
        guard try await fresh(screen, frame: frame) else {
          changes += 1
          guard changes <= 3 else {
            throw VoiceDesktopFailure("The window kept changing. I stopped before acting.")
          }
          continue
        }
        if let website { try await launcher.waitForWebsite(website, pid: frame.pid) }
        try check(frame.pid)
        point?(control.bounds)
        status?(description)
        try check(frame.pid)
        let result: String
        do {
          result = try await desktop.perform(action, in: frame, approved: review)
        } catch is DynamicObservationChanged {
          changes += 1
          guard changes <= 3 else {
            throw VoiceDesktopFailure("The controls kept changing. I stopped.")
          }
          continue
        }
        try check(frame.pid)
        enteredMediaSearch = false
        refreshResultsOnMiss = false
        if media != nil, case .fill = action { refreshResultsOnMiss = true }
        if media != nil, case .press = action {
          dispatchedPlay = isPlay
          if isPlay { playedRow = (screen.windowID, control.bounds) }
          enteredMediaSearch = ["browse", "search", "find", "open search", "show search"].contains(
            label)
        }
        if case .pressThen(_, let label, let text) = step {
          hint = Hint(
            label: label, text: text, previous: frame, image: screen.image, finalField: false)
        } else if case .pressToFill(_, let label, let text) = step {
          hint = Hint(
            label: label, text: text, previous: frame, image: screen.image, finalField: true)
        } else if case .fillFinal(_, let value) = step,
          DynamicFieldProof.permitsLocalFinish(goal: goal, value: value)
        {
          // The executor has already read back the exact native field. Require
          // independent pixels in that same field before reporting success.
          try await Task.sleep(for: .milliseconds(60))
          try check(frame.pid)
          let after = try await capture(frame.pid, frame.windowBounds)
          try check(frame.pid)
          if let website { try await launcher.waitForWebsite(website, pid: frame.pid) }
          if after.foregroundPID == frame.pid, after.windowID == screen.windowID,
            after.screenRect == screen.screenRect,
            await DynamicFieldProof.visible(
              value, in: control.bounds, window: frame.windowBounds, screen: after)
          {
            try check(frame.pid)
            verifiedCompletion = true
            return .finished("I verified the requested text in “" + control.label + "”.")
          }
        }
        seen.insert(key)
        observedAction = true
        history.append(String((description + ". " + result).prefix(380)))
        waits = 0
        try await Task.sleep(for: .milliseconds(85))
      }
    }
    throw VoiceDesktopFailure(
      observedAction
        ? "I reached the step limit. Check the last change before continuing."
        : "I couldn’t verify a safe next step.")
  }
}
