import AppKit
import SwiftUI
import Testing

@testable import OpenCompanion

@Suite @MainActor struct ConversationFollowUpTests {
  private static let followUps = #"{"type":"nextSteps","nextSteps":["Why does light bend?","Compare two examples"]}"#

  private func decode(_ wire: String) throws -> ProviderUnit {
    try JSONDecoder().decode(ProviderUnit.self, from: Data(wire.utf8))
  }

  @Test func optionalUnitIsBoundedAndCannotBeTheWholeAnswer() async throws {
    let questions = try #require(try decode(Self.followUps).nextSteps?.values)
    #expect(questions == ["Why does light bend?", "Compare two examples"])
    for malformed in ["[]", "1", #"["a","b","c"]"#, #"[42]"#] {
      let unit = try decode(#"{"type":"nextSteps","nextSteps":"# + malformed + "}")
      #expect(unit.nextSteps?.values.isEmpty == true)
    }
    let deduped = try decode(#"{"type":"nextSteps","nextSteps":["See examples","see examples"]}"#)
    #expect(deduped.nextSteps?.values == ["See examples"])
    var stream = ProviderTextStreamDecoder()
    try await stream.append(Self.followUps + "\n", onUnit: { _ in })
    #expect(stream.acceptedUnits == 0)
  }

  @Test func eightUntappedRowsSnoozeForAnHourAndTappingResetsTheCount() {
    let now = Date(timeIntervalSince1970: 1_000)
    var prefs = FollowUpPreferences()
    for _ in 0..<7 { prefs.recordUntappedRow(at: now) }
    #expect(prefs.allows(at: now) && prefs.ignored == 7)
    prefs.recordUntappedRow(at: now)
    #expect(!prefs.allows(at: now.addingTimeInterval(3_599)))
    #expect(prefs.allows(at: now.addingTimeInterval(3_600)))
    prefs.reset(enabled: true)
    #expect(prefs.ignored == 0 && prefs.snoozedUntil == nil)
    #expect(FollowUpPreferences.requestedSetting("Please stop suggesting next steps.") == false)
    #expect(FollowUpPreferences.requestedSetting("Explain how to turn off next steps") == nil)
    #expect(FollowUpPills.revealAnimation(reduceMotion: true) == nil)
    #expect(FollowUpPills.revealAnimation(reduceMotion: false) != nil)
  }

  @Test func tappingTheVisibleQuestionSubmitsOnceAndStaleClicksCannotOverwriteADraft() async throws {
    var turns: [ReasoningTurnInput] = []
    let model = AppModel(acceptanceMode: true, responseStream: { input, emit, _ in
      turns.append(input)
      try await emit(.init(type: "text", text: "Light bends at the boundary."))
      try await emit(try self.decode(Self.followUps))
    })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.input = "What is refraction?"
    model.send()
    try await waitForIdle(model)
    let first = try #require(model.availableFollowUps)
    #expect(first.id == model.messages.last?.id)
    #expect(turns.count == 1 && turns[0].responsePolicy.requestsNextSteps)
    #expect(model.messages.count == 2)
    model.didShowFollowUps(first.id)
    model.input = "unfinished draft"
    model.chooseFollowUp(first.questions[0], rowID: first.id)
    #expect(model.input == "unfinished draft" && !model.busy && turns.count == 1)
    model.input = ""
    model.chooseFollowUp("Unlisted prompt", rowID: first.id)
    #expect(!model.busy)
    model.chooseFollowUp(first.questions[0], rowID: first.id)
    model.chooseFollowUp(first.questions[1], rowID: first.id)
    try await waitForIdle(model)
    #expect(turns.count == 2)
    #expect(turns.last?.messages.last?.text == first.questions[0] && turns.last?.image == nil)
    #expect(model.messages.count == 4)
    #expect(model.availableFollowUps?.id != first.id && model.nextStepPreferences.ignored == 0)
    model.chooseFollowUp(first.questions[0], rowID: first.id)
    #expect(!model.busy)
    model.input = "Turn off next steps"
    model.send()
    #expect(model.availableFollowUps == nil && !model.nextStepPreferences.enabled)
    #expect(turns.count == 2)
    model.input = "What is dispersion?"
    model.send()
    try await waitForIdle(model)
    let disabled = try #require(turns.last?.responsePolicy)
    #expect(!disabled.requestsNextSteps && !disabled.instructions.contains("nextSteps"))
    #expect(model.availableFollowUps == nil)
    model.newConversation()
    model.chooseFollowUp(first.questions[0], rowID: first.id)
    #expect(model.messages.isEmpty && !model.busy)
  }

  private func completedFollowUpModel() async throws -> AppModel {
    _ = NSApplication.shared
    let model = AppModel(acceptanceMode: true, responseStream: { _, emit, _ in
      try await emit(.init(type: "text", text: "Light changes direction."))
      try await emit(try self.decode(Self.followUps))
    })
    model.configuration.speechEnabled = false
    model.input = "What is refraction?"
    model.send()
    try await waitForIdle(model)
    _ = try #require(model.availableFollowUps)
    return model
  }

  @Test func mountingAnUnorderedPanelDoesNotCountAsSeeingSuggestions() async throws {
    let model = try await completedFollowUpModel()
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 540, height: 80),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: FollowUpPills(model: model).frame(width: 540, height: 80))
    panel.contentView = host
    defer { panel.contentView = nil; panel.isReleasedWhenClosed = false; panel.close() }
    host.layoutSubtreeIfNeeded()
    model.stop()
    #expect(model.nextStepPreferences.ignored == 0)
  }

  @Test func nativeButtonsExposeTheCompleteQuestionToAccessibility() async throws {
    let model = try await completedFollowUpModel()
    defer { model.stop() }
    let row = try #require(model.availableFollowUps)
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 540, height: 80),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: FollowUpPills(model: model).frame(width: 540, height: 80))
    panel.contentView = host
    defer { panel.contentView = nil; panel.isReleasedWhenClosed = false; panel.close() }
    panel.ignoresMouseEvents = true
    panel.orderFrontRegardless()
    let expected = Set(row.questions)
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    var controls: [NSButton]
    var visible: [NSButton]
    var labels: [String]
    repeat {
      host.layoutSubtreeIfNeeded()
      controls = mountedButtons(in: host)
      visible = controls.filter { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
      labels = visible.compactMap { $0.accessibilityLabel() }
      if Set(labels) == expected || ContinuousClock.now >= deadline { break }
      // SwiftUI completes platform-view insertion on an AppKit run-loop turn.
      try await Task.sleep(for: .milliseconds(10))
    } while true
    let mounted = controls.map { $0.accessibilityLabel() ?? "<no label>" }
    #expect(Set(labels) == expected, "Mounted button labels: \(mounted); visible labels: \(labels); host bounds: \(host.bounds)")
    #expect(visible.allSatisfy { $0.accessibilityRole() == .button && $0.acceptsFirstMouse(for: nil) })
    #expect(panel.isVisible && !panel.isKeyWindow)
    let first = try #require(visible.first { $0.accessibilityLabel() == row.questions[0] })
    #expect(first.accessibilityPerformPress())
    try await waitForIdle(model)
    #expect(model.messages.filter { $0.role == "user" && $0.text == row.questions[0] }.count == 1)
    #expect(model.availableFollowUps?.id != row.id)
  }

  private func mountedButtons(in host: NSView) -> [NSButton] {
    var views: [NSView] = [host]
    var controls: [NSButton] = []
    while let view = views.popLast() {
      views.append(contentsOf: view.subviews)
      if let button = view as? NSButton { controls.append(button) }
    }
    return controls
  }

  private func waitForIdle(_ model: AppModel) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!model.busy && model.error == nil)
  }
}
