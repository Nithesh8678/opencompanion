import Foundation
import Testing

@testable import OpenCompanion

private actor PracticeDesktop: SpokenDesktop {
  var events: [String] = []
  func type(pid: pid_t, text: String) -> String {
    events.append("type " + text)
    return "typed"
  }
  func search(pid: pid_t, query: String) -> String {
    events.append("search " + query)
    return "searched"
  }
  func select(pid: pid_t, label: String) -> String {
    events.append("select " + label)
    return "selected"
  }
  func play(pid: pid_t, query: String) -> String {
    events.append("play " + query)
    return "played"
  }
  func draft(pid: pid_t, recipient: String, body: String) -> VoiceSendReview {
    events.append("draft " + recipient + " " + body)
    return VoiceSendReview(id: UUID(), pid: pid, recipient: recipient, body: body)
  }
  func discardReview(_ id: UUID) {}
  func send(_ review: VoiceSendReview) -> String {
    events.append("send")
    return "sent"
  }
}

@MainActor
private final class PracticeHold {
  let desktop = PracticeDesktop()
  let app = URL(fileURLWithPath: "/Applications/Copper Kite.app")
  var front: pid_t = 42
  var opens = 0
  var replies: [String] = []
  var reviews = 0
  var approve = false
  var changeFocus = false

  lazy var session: VoiceActionSession = {
    let app = self.app
    let launcher = VoiceAppLauncher(
      stability: .milliseconds(10), catalog: { [app] },
      launch: { [unowned self] _ in
        self.opens += 1
        return 42
      }, foreground: { _, _ in true })
    let session = VoiceActionSession(
      launcher: launcher, desktop: desktop,
      foreground: { [unowned self] in self.front },
      review: { [unowned self] item in
        self.reviews += 1
        if self.changeFocus { self.front = 43 }
        return self.approve && item.recipient == "Studio" && item.body == "hello"
      })
    session.finished = { [unowned self] in self.replies.append($0) }
    return session
  }()

  func wait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !predicate() && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(predicate())
  }
}

@MainActor
struct VoiceActionSessionTests {
  @Test func launchesDuringSpeechButOnlyActsOnFinalWordsOnce() async throws {
    let f = PracticeHold()
    f.session.begin()
    f.session.partial("open Copper Kite and play First")
    try await f.wait { f.opens == 1 }
    #expect(await f.desktop.events.isEmpty)
    f.session.released()
    f.session.finish("open Copper Kite and play Second", final: true)
    f.session.finish("open Copper Kite and play Second", final: true)
    try await f.wait { f.replies == ["played"] }
    #expect(f.opens == 1)
    #expect(await f.desktop.events == ["play Second"])
  }

  @Test func cancelledIncompleteAndChangedTargetsNeverWrite() async throws {
    let f = PracticeHold()
    f.session.begin()
    f.session.finish("type first", final: true)
    f.session.cancel()
    f.session.begin()
    f.session.finish("type second", final: false)
    try await f.wait { f.replies.count == 1 }
    f.session.begin()
    f.front = 43
    f.session.finish("type third", final: true)
    try await f.wait { f.replies.count == 2 }
    #expect(await f.desktop.events.isEmpty)
  }

  @Test func messageRequiresReviewAndSameForeground() async throws {
    for (approve, changeFocus) in [(false, false), (true, true), (true, false)] {
      let f = PracticeHold()
      f.approve = approve
      f.changeFocus = changeFocus
      f.session.begin()
      f.session.finish("open Copper Kite go to Studio group and send hello", final: true)
      try await f.wait { !f.replies.isEmpty }
      #expect(f.reviews == 1)
      let expected =
        approve && !changeFocus ? ["draft Studio hello", "send"] : ["draft Studio hello"]
      #expect(await f.desktop.events == expected)
    }
  }

  @Test func shortcutRequiresExplicitFinalNameAndApproval() async throws {
    for invalid in [
      "How do I run shortcut Focus", "Run shortcut --help", "Run shortcut A; open B",
      "Run shortcut A then B", "Run shortcut A\nB", "Cancel run shortcut Focus",
    ] {
      #expect(VoiceShortcutAction.name(invalid) == nil)
    }
    for (final, approved) in [(false, true), (true, false), (true, true)] {
      let f = PracticeHold()
      var runs: [String] = []
      var done = false
      let session = VoiceActionSession(
        desktop: f.desktop, foreground: { 42 },
        approveShortcut: { $0 == "Morning Focus" && approved },
        runShortcut: {
          runs.append($0)
          return "fixture only"
        })
      session.finished = { _ in done = true }
      session.begin()
      session.partial("Run shortcut Morning Focus")
      #expect(runs.isEmpty)
      session.finish("Run shortcut Morning Focus.", final: final)
      try await f.wait { done }
      #expect(runs == (final && approved ? ["Morning Focus"] : []))
    }
  }

  @Test func chainedNavigationPrecedesTheFinalSearch() async throws {
    let f = PracticeHold()
    f.session.begin()
    f.session.finish(
      "Open Copper Kite and select the Library tab then search for Rain", final: true)
    try await f.wait { !f.replies.isEmpty }
    #expect(await f.desktop.events == ["select Library", "search Rain"])
  }

  @Test func correctedCurrentAppCommandCancelsPendingLaunch() async throws {
    let f = PracticeHold()
    f.session.begin()
    f.session.partial("open Copper Kite")
    f.session.finish("type Hello there", final: true)
    try await f.wait { f.replies == ["typed"] }
    try await Task.sleep(for: .milliseconds(40))
    #expect(f.opens == 0)
    #expect(await f.desktop.events == ["type Hello there"])
  }
}
