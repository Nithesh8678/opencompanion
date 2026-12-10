import AppKit
import ApplicationServices
import CryptoKit

struct DynamicPractice {
  let pid: pid_t
  let planner: DynamicPlanner
  let runner: DynamicTaskRunner

  @MainActor func permitsMedia(_ text: String) -> Bool {
    guard DynamicTaskAcceptance.music, !VoiceActionIntent.hasExplicitOpen(text),
      case .play = VoiceActionIntent.parse(text)
    else { return false }
    return true
  }
}

/// Real planner and native execution against one synthetic child window. Only a
/// one-byte state assertion leaves the child through the test pipe. Screenshots
/// are supplied by the ordinary window capture path, never a desktop fallback.
@MainActor
enum DynamicTaskAcceptance {
  static let flag = "--owned-dynamic-task-acceptance"
  private static let childFlag = "--practice-window"
  static let music = ProcessInfo.processInfo.environment["OPENCOMPANION_PRACTICE_MUSIC"] == "1"
  static let library = ProcessInfo.processInfo.environment["OPENCOMPANION_PRACTICE_LIBRARY"] == "1"
  private static var requestedName: String { library ? "Coastal Maps" : "Amber Lantern" }

  static func run() async -> Never {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      if args == [flag, childFlag] {
        DispatchQueue.global().asyncAfter(deadline: .now() + 150) { exit(2) }
        try await host()
        exit(0)
      }
      let access = CompanionPermissionSnapshot.current()
      print(
        "Access microphone=\(access.microphoneAllowed) speech=\(access.speechAllowed) screen=\(access.screen) accessibility=\(access.accessibility) input=\(access.input)"
      )
      guard args == [flag], AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
        throw VoiceDesktopFailure(
          "Use the signed app with Accessibility and Screen Recording access.")
      }
      let environment = ProcessInfo.processInfo.environment
      guard let path = environment["OPENCOMPANION_FIXTURE_CODEX_PATH"], path.hasPrefix("/"),
        FileManager.default.isExecutableFile(atPath: path)
      else {
        throw VoiceDesktopFailure("Supply an absolute executable OPENCOMPANION_FIXTURE_CODEX_PATH.")
      }
      let model = environment["OPENCOMPANION_OWNED_MODEL"] ?? ""
      let planner = DynamicPlanner(
        codex: CodexProvider(), executable: path, model: model,
        guidanceModel: model.isEmpty ? .terra : .conversation, sessionID: UUID())
      do {
        let start = ProcessInfo.processInfo.systemUptime
        try await planner.prepare()
        report("Provider preparation", since: start)
        if let name = environment["OPENCOMPANION_PRACTICE_WEBSITE"] {
          try await exerciseWebsite(planner, name: name)
        } else {
          try await exercise(planner)
        }
      } catch {
        await planner.close()
        throw error
      }
      await planner.close()
      print("OWNED_DYNAMIC_TASK_PASSED")
      exit(0)
    } catch {
      FileHandle.standardError.write(
        Data("OWNED_DYNAMIC_TASK_FAILED: \(error.localizedDescription)\n".utf8))
      exit(1)
    }
  }

  /// Exercise real intent inference with an empty catalog. Never open a browser,
  /// inspect another app, or let a website-only request fall through to a screenshot.
  private static func exerciseWebsite(_ planner: DynamicPlanner, name: String) async throws {
    let goal = "Open " + name
    let start = ProcessInfo.processInfo.systemUptime
    let decision = try await planner.decide(
      task: goal, app: "", history: [], screen: nil, controls: "")
    guard case .open(_, let homepage) = decision else { throw DynamicPlanner.invalid }
    let destination = try WebDestination(name: name, homepage: homepage, goal: goal)
    guard !destination.requiresReview else { throw WebsiteFailure.invalid }
    let browserPID: pid_t = 1_500_000
    var opened: [URL] = []
    let browser = WebsiteLauncher(
      browser: { URL(fileURLWithPath: "/Practice Browser.app") },
      front: { _ in browserPID }, document: { _ in nil },
      dispatch: { url, _ in
        opened.append(url)
        return browserPID
      })
    let runner = DynamicTaskRunner(
      planner: planner, capture: { _, _ in throw DynamicPlanner.invalid },
      foreground: { browserPID },
      launcher: VoiceAppLauncher(catalog: { [] }, websites: browser))
    let outcome = try await runner.run(
      goal: goal, origin: nil, initial: .open(name, homepage: homepage))
    guard case .finished = outcome, opened == [destination.url],
      TaskWebsite.known(name: name, goal: goal) == destination.url.absoluteString
    else { throw DynamicPlanner.invalid }
    print("Simulated browser dispatch " + destination.url.absoluteString)
    report("Request through simulated dispatch", since: start)
  }

  private static func report(_ label: String, since start: TimeInterval) {
    print("\(label) \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
  }

  private static func byte(_ file: FileHandle) async throws -> UInt8? {
    try await Task.detached { try file.read(upToCount: 1)?.first }.value
  }

  private static func host() async throws {
    _ = NSApp.setActivationPolicy(.regular)
    let fixture = ProjectWindow()
    defer { fixture.window.close() }
    fixture.window.center()
    fixture.window.makeKeyAndOrderFront(nil)
    NSApp.activate()
    let deadline = ContinuousClock.now + .seconds(8)
    while !fixture.front && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(30))
    }
    while try await byte(.standardInput) == 1 {
      guard fixture.front else { throw VoiceDesktopFailure("Practice window lost focus.") }
      let state: UInt8
      if fixture.openCount == 0 && fixture.name.superview == nil {
        state = 0
      } else if fixture.openCount == 1 && fixture.name.superview != nil {
        let value = fixture.name.currentEditor()?.string ?? fixture.name.stringValue
        guard value.isEmpty || value == (music ? "Blue Harbor" : requestedName) else {
          throw VoiceDesktopFailure("The field contained an unexpected value.")
        }
        if music && !value.isEmpty {
          state = try fixture.musicState()
        } else {
          state = value.isEmpty ? 1 : 2
        }
      } else {
        throw VoiceDesktopFailure("Unexpected navigation in the practice window.")
      }
      fixture.window.displayIfNeeded()
      try FileHandle.standardOutput.write(contentsOf: Data([state]))
    }
  }

  private static func exercise(_ planner: DynamicPlanner) async throws {
    guard let executable = Bundle.main.executableURL else {
      throw VoiceDesktopFailure("Missing signed practice executable.")
    }
    let child = Process()
    child.executableURL = executable
    child.arguments = [flag, childFlag]
    let commands = Pipe()
    let results = Pipe()
    child.standardInput = commands
    child.standardOutput = results
    try child.run()
    defer {
      try? commands.fileHandleForWriting.close()
      if child.isRunning { child.waitUntilExit() }
    }
    let pid = child.processIdentifier
    let deadline = ContinuousClock.now + .seconds(6)
    while child.isRunning && ContinuousClock.now < deadline {
      if let app = NSRunningApplication(processIdentifier: pid),
        app.bundleURL == Bundle.main.bundleURL
      {
        if app.isActive { break }
        NSApp.yieldActivation(to: app)
        _ = app.activate(options: [.activateAllWindows])
      }
      try await Task.sleep(for: .milliseconds(70))
    }
    @MainActor func state() async throws -> UInt8 {
      guard child.isRunning, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
      else {
        throw VoiceDesktopFailure("Only the disposable child may be in front.")
      }
      try commands.fileHandleForWriting.write(contentsOf: Data([1]))
      guard let value = try await byte(results.fileHandleForReading), child.isRunning,
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
      else {
        throw VoiceDesktopFailure("The practice window stopped responding or lost focus.")
      }
      return value
    }
    guard try await state() == 0 else { throw VoiceDesktopFailure("Expected a fresh project.") }
    let start = ProcessInfo.processInfo.systemUptime
    let capture = DynamicWindowCapture()
    var phases: [UInt8] = []
    var images = Set<Data>()
    let runner = DynamicTaskRunner(
      planner: planner,
      capture: { target, bounds in
        guard target == pid else { throw VoiceDesktopFailure("Unexpected app switch.") }
        let phase = try await state()
        let evidence = try await capture.capture(pid: pid, bounds: bounds, allowOwnedFixture: true)
        guard try await state() == phase else {
          throw VoiceDesktopFailure("Practice state changed during capture.")
        }
        if phases.last != phase {
          phases.append(phase)
          images.insert(Data(SHA256.hash(data: evidence.image)))
          report("First observed phase \(phase)", since: start)
        }
        return evidence
      }, allowedPID: pid)
    let model = AppModel(
      acceptanceMode: true, practice: DynamicPractice(pid: pid, planner: planner, runner: runner),
      guidanceForegroundPID: { pid }, presentGuidancePanel: { _ in },
      screenGuidanceEnabled: { true })
    model.voice.usesAuthoredRecognition = true
    model.earlyVoiceConsent = { true }
    var targets: [CGPoint] = []
    var released: TimeInterval?
    model.onActionPoint = { point, _ in
      guard let point, let released else { return }
      targets.append(point)
      report("Verified target after release \(targets.count)", since: released)
    }
    let goal =
      music
      ? "Play Blue Harbor by Winter Pines"
      : library
        ? "In this window, get the library ready with Coastal Maps in its search box for me. Leave the query visible."
        : "Could you take care of naming this project \(requestedName) for me? Leave the name visible when you're done."
    guard
      AutomaticRequest.route(goal, policy: .resolve(text: goal, screenGuidanceEnabled: true))
        == (music ? .local : .interpret)
    else {
      throw VoiceDesktopFailure("Expected an automatic task.")
    }
    model.beginPushToTalk()
    guard let id = model.voice.authoredSessionID else {
      throw VoiceDesktopFailure("No voice session.")
    }
    let timeout = ContinuousClock.now + .seconds(90)
    while model.voiceInputState != VoiceInputPhase.listening.label && ContinuousClock.now < timeout
    {
      try await Task.sleep(for: .milliseconds(10))
    }
    model.voice.acceptTranscript(id: id, text: goal, final: false)
    try await Task.sleep(for: .milliseconds(1200))
    guard try await state() == 0 else {
      throw VoiceDesktopFailure("Changed the form before release.")
    }
    released = ProcessInfo.processInfo.systemUptime
    model.endPushToTalk()
    model.voice.acceptTranscript(id: id, text: goal, final: true)
    while model.busy && ContinuousClock.now < timeout {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard !model.busy, let result = model.voiceNotice else {
      model.stop()
      throw VoiceDesktopFailure("The automatic voice task timed out.")
    }
    print("Planner result \(result.prefix(240))")
    guard runner.verifiedCompletion else {
      throw VoiceDesktopFailure("The planner did not confirm success on a fresh screen.")
    }
    let expected: [UInt8] = music ? [0, 1, 2, 3] : [0, 1, 2]
    guard targets.count == expected.count - 1,
      targets.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
    else {
      throw VoiceDesktopFailure("Expected a verified cursor target for each action.")
    }
    guard try await state() == expected.last, phases == expected, images.count == expected.count
    else {
      throw VoiceDesktopFailure(
        "Expected distinct verified screens and the exact requested result.")
    }
    report("Natural request through verified result", since: start)
  }
}

@MainActor
private final class ProjectWindow: NSObject {
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 500, height: 235),
    styleMask: [.titled], backing: .buffered, defer: false)
  let name = NSTextField(frame: NSRect(x: 28, y: 72, width: 444, height: 30))
  private(set) var openCount = 0
  private var musicButtons: [NSButton] = []
  private var selections: [Int] = []
  private let heading = NSTextField(labelWithString: "Untitled project")

  override init() {
    super.init()
    let music = DynamicTaskAcceptance.music
    let library = DynamicTaskAcceptance.library || music
    window.title = music ? "Music player" : library ? "Collection browser" : "Project workspace"
    heading.stringValue =
      music ? "Browse to find music" : library ? "My collection" : "Untitled project"
    window.isRestorable = false
    window.isReleasedWhenClosed = false
    heading.font = .systemFont(ofSize: 22, weight: .semibold)
    heading.frame = NSRect(x: 28, y: 161, width: 444, height: 34)
    let button = NSButton(
      title: music ? "Browse" : library ? "Library" : "Show details", target: self,
      action: #selector(reveal(_:)))
    button.frame = NSRect(x: 23, y: 88, width: 150, height: 36)
    let caption = NSTextField(labelWithString: "Practice workspace · Changes stay in this window")
    caption.frame = NSRect(x: 28, y: 20, width: 444, height: 22)
    for view in [heading, button, caption] as [NSView] { window.contentView?.addSubview(view) }
    name.setAccessibilityLabel(library ? "Search" : "Project name")
    name.placeholderString = library ? "Search" : "Project name"
    name.font = .systemFont(ofSize: 16)
  }

  var front: Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
      && NSApp.keyWindow === window && window.isVisible
  }

  // Deliberately expose two identically named buttons. Only the fresh image
  // and the corresponding control bounds distinguish the requested artist.
  func musicState() throws -> UInt8 {
    if musicButtons.isEmpty {
      name.frame.origin.y = 128
      for (index, artist) in ["Glass Lake", "Winter Pines"].enumerated() {
        let y = CGFloat(83 - index * 36)
        let title = NSTextField(labelWithString: "Blue Harbor    ·    " + artist)
        title.frame = NSRect(x: 28, y: y, width: 300, height: 22)
        let button = NSButton(title: "Play", target: self, action: #selector(play(_:)))
        button.frame = NSRect(x: 348, y: y - 6, width: 108, height: 32)
        button.tag = index
        musicButtons.append(button)
        window.contentView?.addSubview(title)
        window.contentView?.addSubview(button)
      }
    }
    if selections.isEmpty { return 2 }
    guard selections == [1], musicButtons[1].title == "Pause" else {
      throw VoiceDesktopFailure("The wrong result was chosen or playback was repeated.")
    }
    return 3
  }

  @objc private func play(_ sender: NSButton) {
    selections.append(sender.tag)
    sender.title = "Pause"
    heading.stringValue =
      "Playing Blue Harbor · " + (sender.tag == 1 ? "Winter Pines" : "Glass Lake")
  }

  @objc private func reveal(_ sender: NSButton) {
    openCount += 1
    sender.removeFromSuperview()
    heading.stringValue =
      DynamicTaskAcceptance.music
      ? "Find a song" : DynamicTaskAcceptance.library ? "Library" : "Project details"
    let label = NSTextField(
      labelWithString: (DynamicTaskAcceptance.music || DynamicTaskAcceptance.library)
        ? "Search" : "Project name")
    label.frame = NSRect(x: 28, y: 109, width: 444, height: 22)
    window.contentView?.addSubview(label)
    window.contentView?.addSubview(name)
  }
}
