import AppKit
import ApplicationServices

/// This entry point runs before the ordinary delegate, preferences, stores or hotkeys.
/// Only a child of this executable can become a target. Its button stores a string in memory.
@MainActor
enum VoiceNativeFixtureAcceptance {
  static let flag = "--owned-voice-actions-acceptance"
  private static let childFlag = "--practice-window"

  static func run() async -> Never {
    do {
      if Array(CommandLine.arguments.dropFirst()) == [flag, childFlag] {
        // The child exits on EOF even if the parent dies. Bound a stalled pipe as well.
        DispatchQueue.global().asyncAfter(deadline: .now() + 45) { exit(2) }
        try await host()
        exit(0)
      }
      guard Array(CommandLine.arguments.dropFirst()) == [flag], AXIsProcessTrusted() else {
        throw VoiceDesktopFailure(
          "Run the signed app with the acceptance flag and existing Accessibility access.")
      }
      try await exercise()
      print("OWNED_VOICE_ACTIONS_PASSED")
      exit(0)
    } catch {
      FileHandle.standardError.write(
        Data("OWNED_VOICE_ACTIONS_FAILED: \(error.localizedDescription)\n".utf8))
      exit(1)
    }
  }

  // Only a one-byte assertion result crosses back to the parent. No UI values are logged.
  private enum Check: UInt8 {
    case front = 1, note, search, played, draft, change, clear, sent, music, requestedSong, nextSong
  }

  private static func readByte(_ file: FileHandle) async throws -> UInt8? {
    try await Task.detached { try file.read(upToCount: 1)?.first }.value
  }

  private static func host() async throws {
    _ = NSApp.setActivationPolicy(.regular)
    let fixture = VoicePracticeWindow()
    defer { fixture.window.close() }
    fixture.window.center()
    fixture.window.makeKeyAndOrderFront(nil)
    NSApp.activate()
    let deadline = ContinuousClock.now + .seconds(8)
    while !fixture.isFront && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(30))
    }
    while let byte = try await readByte(.standardInput), let check = Check(rawValue: byte) {
      try fixture.checkFocus()
      let ok: Bool
      switch check {
      case .front: ok = true
      case .note: ok = fixture.editor.string == "Public test note"
      case .search:
        ok = fixture.search.stringValue == "Copper Skies"
        if ok { fixture.showResult() }
      case .played:
        ok = fixture.playCount == 1 && fixture.play.title == "Pause Copper Skies"
      case .music:
        fixture.showMusic()
        ok = true
      case .requestedSong:
        ok = fixture.requestedSongPlaying
      case .nextSong:
        ok = fixture.nextSongPlaying
      case .draft:
        ok =
          fixture.message.stringValue == "Hello from the practice window"
          && fixture.deliveries.isEmpty
      case .change:
        fixture.changeDraft("Changed after review")
        ok = fixture.deliveries.isEmpty
      case .clear:
        ok = fixture.deliveries.isEmpty && fixture.message.stringValue == "Changed after review"
        if ok { fixture.changeDraft("") }
      case .sent:
        let end = ContinuousClock.now + .seconds(1)
        while fixture.deliveries.isEmpty && ContinuousClock.now < end {
          try await Task.sleep(for: .milliseconds(15))
        }
        ok = fixture.deliveries == ["Hello from the practice window"]
      }
      try fixture.checkFocus()
      try FileHandle.standardOutput.write(contentsOf: Data([ok ? 1 : 0]))
    }
  }

  private static func exercise() async throws {
    guard let executable = Bundle.main.executableURL else {
      throw VoiceDesktopFailure("The signed fixture executable is missing.")
    }
    let child = Process()
    child.executableURL = executable
    child.arguments = [flag, childFlag]
    let commands = Pipe()
    let results = Pipe()
    child.standardInput = commands
    child.standardOutput = results
    defer {
      try? commands.fileHandleForWriting.close()
      if child.isRunning { child.waitUntilExit() }
    }
    func check(_ assertion: Check) async throws {
      guard child.isRunning else { throw VoiceDesktopFailure("The practice window exited.") }
      try commands.fileHandleForWriting.write(contentsOf: Data([assertion.rawValue]))
      guard try await readByte(results.fileHandleForReading) == 1, child.isRunning,
        NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier
      else { throw VoiceDesktopFailure("Owned window check failed at \(assertion).") }
    }
    let executor = VoiceDesktopExecutor()
    let track = "Copper Skies"
    let recipient = "Practice Room"
    let body = "Hello from the practice window"
    func report(_ name: String, _ start: TimeInterval) {
      print("\(name) \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
    }
    // Supply a single synthetic catalog entry and a private child launch transport.
    // The production parser, stability interval, session, foreground and AX checks run unchanged.
    let app = URL(fileURLWithPath: "/Applications/Practice Editor.app")
    let started = ProcessInfo.processInfo.systemUptime
    var reopenCount = 0
    let launcher = VoiceAppLauncher(
      catalog: { [app] },
      launch: { url in
        guard url == app else { throw VoiceDesktopFailure("Unexpected launch.") }
        if child.isRunning {
          try await check(.front)
          reopenCount += 1
          return child.processIdentifier
        }
        try child.run()
        report("Partial to practice process start", started)
        let deadline = ContinuousClock.now + .seconds(5)
        while child.isRunning, ContinuousClock.now < deadline {
          if let practice = NSRunningApplication(processIdentifier: child.processIdentifier),
            practice.bundleURL == Bundle.main.bundleURL
          {
            if practice.isActive { break }
            NSApp.yieldActivation(to: practice)
            _ = practice.activate(options: [.activateAllWindows])
          }
          try await Task.sleep(for: .milliseconds(80))
        }
        return child.processIdentifier
      },
      foreground: { url, pid in
        url == app && child.isRunning && pid == child.processIdentifier
          && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
      })
    let session = VoiceActionSession(
      launcher: launcher, desktop: executor,
      foreground: {
        guard child.isRunning,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier
        else { return nil }
        return child.processIdentifier
      })
    defer { session.cancel() }
    var reply: String?
    session.finished = { reply = $0 }
    session.begin()
    session.partial("Open Practice Editor")
    session.partial("Open Practice Editor and type")
    let deadline = ContinuousClock.now + .seconds(8)
    while !child.isRunning
      || NSWorkspace.shared.frontmostApplication?.processIdentifier != child.processIdentifier,
      ContinuousClock.now < deadline
    {
      try await Task.sleep(for: .milliseconds(15))
    }
    try await check(.front)
    report("Partial to verified practice window", started)
    let pid = child.processIdentifier
    var start = ProcessInfo.processInfo.systemUptime
    session.released()
    session.finish("Open Practice Editor and type Public test note", final: true)
    let end = ContinuousClock.now + .seconds(5)
    while reply == nil && ContinuousClock.now < end {
      try await Task.sleep(for: .milliseconds(5))
    }
    guard let reply else { throw VoiceDesktopFailure("No action result.") }
    print(reply)
    try await check(.note)
    report("Synthetic final transcript to verified editor", start)
    do {
      _ = try await executor.type(pid: pid, text: "Must not replace the note")
      throw FixtureFailure.unexpectedWrite
    } catch is VoiceDesktopFailure {}
    try await check(.note)
    start = ProcessInfo.processInfo.systemUptime
    _ = try await executor.search(pid: pid, query: track)
    try await check(.search)
    report("Verified search", start)
    start = ProcessInfo.processInfo.systemUptime
    _ = try await executor.play(pid: pid, query: track)
    try await check(.played)
    report("Verified synthetic Play to Pause", start)
    _ = try await executor.play(pid: pid, query: track)
    try await check(.played)

    let stale = try await executor.draft(pid: pid, recipient: recipient, body: body)
    try await check(.draft)
    try await check(.change)
    do {
      _ = try await executor.send(stale)
      throw FixtureFailure.changedDraft
    } catch is VoiceDesktopFailure {}
    try await check(.clear)
    start = ProcessInfo.processInfo.systemUptime
    let review = try await executor.draft(pid: pid, recipient: recipient, body: body)
    guard review.pid == pid, review.recipient == recipient, review.body == body else {
      throw VoiceDesktopFailure("The draft review did not match the owned fixture.")
    }
    try await check(.draft)
    report("Verified draft review", start)
    // Simulate approval only for the above synthetic draft in our own child.
    start = ProcessInfo.processInfo.systemUptime
    _ = try await executor.send(review)
    try await check(.sent)
    report("Verified in-memory button press", start)
    do {
      _ = try await executor.send(review)
      throw FixtureFailure.replayedApproval
    } catch is VoiceDesktopFailure {}
    try await check(.sent)
    print("Rejected occupied editor, changed draft and approval replay.")

    // Two distinct holds against the same app. Exercise automatic intent routing and
    // the native session, with no model, personal application or network fallback.
    try await check(.music)
    let opened = try await speak("Open Practice Editor", session: session)
    guard reopenCount == 1, opened == "Opened the app." else {
      throw VoiceDesktopFailure("The separate open request did not reach the practice app.")
    }
    try await check(.front)
    start = ProcessInfo.processInfo.systemUptime
    let playback = try await speak("Play the yellow song from Coldplay", session: session)
    try await check(.requestedSong)
    guard playback == "The requested item now shows Pause." else {
      throw VoiceDesktopFailure(
        "The app did not verify playback after pressing the requested song.")
    }
    report("Separate follow-up to verified search, exact artist and simulated playback", start)
    start = ProcessInfo.processInfo.systemUptime
    _ = try await speak("Play Northern Lights by River Glass", session: session)
    try await check(.nextSong)
    report("Second artist using the same search field", start)
  }

  private static func speak(_ text: String, session: VoiceActionSession) async throws -> String {
    guard
      AutomaticRequest.route(text, policy: .resolve(text: text, screenGuidanceEnabled: true))
        == .local
    else { throw VoiceDesktopFailure("The practice request missed automatic native routing.") }
    var response: String?
    session.finished = { response = $0 }
    session.begin()
    session.partial(text)
    session.released()
    session.finish(text, final: true)
    let deadline = ContinuousClock.now + .seconds(8)
    while response == nil && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    guard let response else { throw VoiceDesktopFailure("No follow-up action result.") }
    print(response)
    return response
  }

  private enum FixtureFailure: LocalizedError {
    case unexpectedWrite, changedDraft, replayedApproval
    var errorDescription: String? { "Expected refusal for \(self)." }
  }
}

@MainActor
private final class VoicePracticeWindow: NSObject {
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 420, height: 260),
    styleMask: [.titled], backing: .buffered, defer: false)
  let editor = NSTextView(frame: NSRect(x: 24, y: 168, width: 372, height: 60))
  let search = NSSearchField(frame: NSRect(x: 24, y: 122, width: 220, height: 26))
  let play = NSButton(title: "Play Copper Skies", target: nil, action: nil)
  let message = NSTextField(frame: NSRect(x: 24, y: 72, width: 270, height: 26))
  private let send = NSButton(title: "Send", target: nil, action: nil)
  private(set) var playCount = 0
  private(set) var deliveries: [String] = []
  private let reveal = NSButton(title: "Search", target: nil, action: nil)
  private let otherArtist = NSButton(
    title: "Play Yellow by Another Artist", target: nil, action: nil)
  private let requested = NSButton(title: "Play Yellow by Coldplay", target: nil, action: nil)
  private var revealCount = 0
  private var selectedSongs: [String] = []

  override init() {
    super.init()
    window.title = "Practice Room"
    window.isRestorable = false
    window.isReleasedWhenClosed = false
    editor.isRichText = false
    editor.setAccessibilityLabel("Editor")
    search.placeholderString = "Search"
    search.setAccessibilityLabel("Search")
    search.recentsAutosaveName = nil
    message.placeholderString = "Message"
    message.setAccessibilityLabel("Message")
    play.frame = NSRect(x: 250, y: 120, width: 150, height: 30)
    play.target = self
    play.action = #selector(playLocally)
    send.frame = NSRect(x: 302, y: 70, width: 94, height: 30)
    send.target = self
    send.action = #selector(recordLocally)
    let caption = NSTextField(labelWithString: "Disposable test only. No network or delivery.")
    caption.frame = NSRect(x: 24, y: 22, width: 372, height: 22)
    for view: NSView in [editor, search, message, send, caption] {
      window.contentView?.addSubview(view)
    }
  }

  var isFront: Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
      && NSApp.keyWindow === window && window.isVisible
  }

  func checkFocus() throws {
    guard isFront else {
      throw VoiceDesktopFailure("The disposable practice window must stay frontmost.")
    }
  }

  func showResult() { window.contentView?.addSubview(play) }

  func showMusic() {
    window.endEditing(for: nil)
    window.title = "Practice music"
    window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 260))
    search.removeFromSuperview()
    search.stringValue = ""
    reveal.frame = NSRect(x: 24, y: 192, width: 120, height: 30)
    reveal.target = self
    reveal.action = #selector(revealSearch)
    window.contentView?.addSubview(reveal)
  }

  private var correctQuery: Bool {
    search.stringValue.caseInsensitiveCompare("yellow") == .orderedSame
  }

  var requestedSongPlaying: Bool {
    revealCount == 1 && correctQuery && selectedSongs == ["Play Yellow by Coldplay"]
      && requested.title == "Pause Yellow by Coldplay"
  }

  var nextSongPlaying: Bool {
    search.stringValue == "Northern Lights"
      && selectedSongs == ["Play Yellow by Coldplay", "Play Northern Lights by River Glass"]
      && requested.title == "Pause Northern Lights by River Glass"
  }

  @objc private func revealSearch() {
    revealCount += 1
    reveal.removeFromSuperview()
    search.frame = NSRect(x: 24, y: 192, width: 300, height: 26)
    window.contentView?.addSubview(search)
    // AX writes need not emit AppKit editing notifications. Poll only this owned
    // field and publish results asynchronously, like a network-backed search.
    Task { @MainActor in
      let end = ContinuousClock.now + .seconds(5)
      while !correctQuery && ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(20))
      }
      guard correctQuery else { return }
      try await Task.sleep(for: .milliseconds(80))
      for (index, button) in [otherArtist, requested].enumerated() {
        button.frame = NSRect(x: 24, y: 136 - CGFloat(index) * 44, width: 310, height: 32)
        button.target = self
        button.action = #selector(selectSong(_:))
        window.contentView?.addSubview(button)
      }
      while search.stringValue != "Northern Lights" && ContinuousClock.now < end {
        try await Task.sleep(for: .milliseconds(20))
      }
      guard search.stringValue == "Northern Lights" else { return }
      requested.title = "Play Northern Lights by River Glass"
    }
  }

  @objc private func selectSong(_ sender: NSButton) {
    selectedSongs.append(sender.title)
    sender.title = sender.title.replacingOccurrences(of: "Play ", with: "Pause ")
  }

  func changeDraft(_ text: String) {
    window.endEditing(for: nil)
    message.stringValue = text
  }

  @objc private func playLocally() {
    playCount += 1
    play.title = "Pause Copper Skies"
  }

  @objc private func recordLocally() {
    deliveries.append(message.stringValue)
  }
}
