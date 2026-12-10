import AppKit
import ApplicationServices
import CryptoKit

/// Real planner and native execution against one synthetic child window. Only a
/// one-byte state assertion leaves the child through the test pipe. Screenshots
/// are supplied by the ordinary window capture path, never a desktop fallback.
@MainActor
enum DynamicTaskAcceptance {
  static let flag = "--owned-dynamic-task-acceptance"
  private static let childFlag = "--practice-window"
  private static let requestedName = "Amber Lantern"

  static func run() async -> Never {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      if args == [flag, childFlag] {
        DispatchQueue.global().asyncAfter(deadline: .now() + 150) { exit(2) }
        try await host()
        exit(0)
      }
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
        try await exercise(planner)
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
        guard value.isEmpty || value == requestedName else {
          throw VoiceDesktopFailure("The field contained an unexpected value.")
        }
        state = value.isEmpty ? 1 : 2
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
    var targets = [CGRect]()
    runner.point = { bounds in
      targets.append(bounds)
      report("Verified target before action \(targets.count)", since: start)
    }
    let goal =
      "Could you take care of naming this project \(requestedName) for me? Leave the name visible when you're done."
    let outcome = try await runner.run(goal: goal, origin: pid)
    guard case .finished(let result) = outcome else {
      throw VoiceDesktopFailure("The request was routed to conversation or guidance.")
    }
    print("Planner result \(result.prefix(240))")
    guard runner.verifiedCompletion else {
      throw VoiceDesktopFailure("The planner did not confirm success on a fresh screen.")
    }
    guard targets.count == 2, targets.allSatisfy({ !$0.isEmpty }) else {
      throw VoiceDesktopFailure("Expected two verified cursor targets.")
    }
    guard try await state() == 2, phases == [0, 1, 2], images.count == 3 else {
      throw VoiceDesktopFailure(
        "Expected three distinct verified screens and the exact requested name.")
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
  private let heading = NSTextField(labelWithString: "Untitled project")

  override init() {
    super.init()
    window.title = "Project workspace"
    window.isRestorable = false
    window.isReleasedWhenClosed = false
    heading.font = .systemFont(ofSize: 22, weight: .semibold)
    heading.frame = NSRect(x: 28, y: 161, width: 444, height: 34)
    let button = NSButton(title: "Show details", target: self, action: #selector(reveal(_:)))
    button.frame = NSRect(x: 23, y: 88, width: 150, height: 36)
    let caption = NSTextField(labelWithString: "Practice workspace · Changes stay in this window")
    caption.frame = NSRect(x: 28, y: 20, width: 444, height: 22)
    for view in [heading, button, caption] as [NSView] { window.contentView?.addSubview(view) }
    name.setAccessibilityLabel("Project name")
    name.placeholderString = "Project name"
    name.font = .systemFont(ofSize: 16)
  }

  var front: Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
      && NSApp.keyWindow === window && window.isVisible
  }

  @objc private func reveal(_ sender: NSButton) {
    openCount += 1
    sender.removeFromSuperview()
    heading.stringValue = "Project details"
    let label = NSTextField(labelWithString: "Project name")
    label.frame = NSRect(x: 28, y: 109, width: 444, height: 22)
    window.contentView?.addSubview(label)
    window.contentView?.addSubview(name)
  }
}
