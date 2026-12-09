import AppKit
import struct CompanionCore.SceneDocument
import struct CompanionCore.SceneNode
import Testing

@testable import OpenCompanion

@Suite @MainActor struct CursorGuidanceNarrationTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_OFFSCREEN_CURSOR"] == "1"))
  func isolatedCursorAcceptance() async throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let output = root.appendingPathComponent(".build/cursor-acceptance")
      .appendingPathComponent(UUID().uuidString)
    print("Offscreen cursor evidence at \(output.path)")
    try await CursorCompanionAcceptance.runOffscreen(output: output)
    let receipt = try JSONSerialization.jsonObject(
      with: Data(contentsOf: output.appendingPathComponent("cursor-acceptance.json"))) as? [String: Any]
    #expect(receipt?["result"] as? String == "passed")
    #expect(receipt?["mode"] as? String == "offscreen")
    #expect(receipt?["frontmostUnchanged"] == nil)
  }

  @Test func writingBorrowsTheCursorAndReturnsToTheLatestScenePoint() throws {
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    let display = CGRect(x: -1_200, y: 0, width: 1_200, height: 800)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    let document = SceneDocument(
      id: "lesson", nodes: [
        SceneNode(id: "part", kind: .rectangle, width: 40, height: 30, fill: "#55BBEE")
      ])
    model.scene = document
    model.busy = true
    let generation = model.taskGeneration
    let authority = try SceneFocusAuthority.make(
      presentationLease: UUID(), generation: generation, beatID: UUID(),
      document: document, focusID: "part")
    cursor.sceneNodeVisitBounds = { _ in display }
    cursor.setReduceMotionForAcceptance(true)
    cursor.beginResponse(generation: generation)
    let started = cursor.visitSceneNode(authority: authority, point: CGPoint(x: -300, y: 200))
    #expect(started)
    let tip = CGPoint(x: -700, y: 350)
    cursor.writeLesson(at: tip, generation: generation)
    let writing = cursor.snapshot
    #expect(writing.bodyCenter.x > tip.x && writing.bodyCenter.x < tip.x + 9)
    #expect(writing.bodyCenter.y < tip.y && writing.bodyCenter.y > tip.y - 9)
    #expect(writing.ignoresMouseEvents && !writing.canBecomeKey)
    cursor.writeLesson(at: nil, generation: generation &+ 1)
    cursor.writeLesson(at: CGPoint(x: CGFloat.nan, y: 20), generation: generation)
    let latest = CGPoint(x: -250, y: 450)
    let updated = cursor.updateSceneNodeVisit(authority: authority, point: latest)
    #expect(updated)
    #expect(cursor.snapshot.bodyCenter == writing.bodyCenter)
    cursor.writeLesson(at: nil, generation: generation)
    #expect(cursor.snapshot.bodyCenter == SceneCursorVisit.bodyCenter(for: latest))
    cursor.writeLesson(at: tip, generation: generation)
    cursor.cancel(generation: generation)
    cursor.writeLesson(at: tip, generation: generation)
    #expect(cursor.snapshot.following && cursor.snapshot.generation == nil)
  }

  @Test func silentCaptionWaitsForWritingAndReturnContact() async throws {
    let model = AppModel(acceptanceMode: true)
    let display = CGRect(x: 0, y: 0, width: 800, height: 600)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    model.busy = true
    var writing = true
    model.lessonWritingPending = { writing }
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    var completed: [VoiceNarrationContext] = []
    cursor.onNarrationCaptionCompleted = { completed.append($0) }
    cursor.setReduceMotionForAcceptance(true)
    cursor.beginResponse(generation: context.generation)
    let accepted = cursor.beginNarration(text: "Light", context: context, nativeSpeech: false)
    #expect(accepted)
    try await Task.sleep(for: .milliseconds(180))
    #expect(cursor.snapshot.text == "Light" && completed.isEmpty)
    writing = false
    try await Task.sleep(for: .milliseconds(100))
    #expect(completed.isEmpty)
    let deadline = ContinuousClock.now + .seconds(2)
    while completed.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(completed == [context])
  }

  @Test func silentTeachingReportsCumulativeUTF16AndAllowsSynchronousCancellation() async throws {
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    let display = CGRect(x: 0, y: 0, width: 800, height: 600)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    cursor.beginResponse(generation: context.generation)
    var ends: [Int] = []
    cursor.onNarrationReveal = { [weak cursor] owner, end in
      #expect(owner == context)
      ends.append(end)
      if ends.count == 2 { cursor?.cancel(generation: owner.generation) }
    }
    let text = "Egg🦋 then caterpillar"
    let accepted = cursor.beginNarration(text: text, context: context, nativeSpeech: false)
    #expect(accepted)
    let deadline = ContinuousClock.now + .seconds(3)
    while ends.count < 2 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(15))
    }
    let first = try #require(ends.first)
    let second = try #require(ends.last)
    #expect(first < second && second <= text.utf16.count)
    #expect(second >= "Egg🦋".utf16.count)
    #expect(cursor.snapshot.text.isEmpty)
    try await Task.sleep(for: .milliseconds(300))
    #expect(ends.count == 2 && cursor.snapshot.text.isEmpty)
  }

  @Test func sameSentenceCanSwitchPartsWithoutDetouringToTheMouse() async throws {
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    let display = CGRect(x: 0, y: 0, width: 1_200, height: 800)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    let document = SceneDocument(
      id: "lesson", nodes: [
        SceneNode(id: "first", kind: .rectangle, width: 40, height: 30, fill: "#55BBEE"),
        SceneNode(id: "second", kind: .ellipse, x: 100, width: 50, height: 50, fill: "#EE8833"),
      ])
    model.scene = document
    model.busy = true
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    let lease = UUID()
    func authority(_ id: String) throws -> SceneFocusAuthority {
      try .make(presentationLease: lease, generation: context.generation,
        beatID: context.narrationID, document: document, focusID: id)
    }
    let first = try authority("first")
    let second = try authority("second")
    cursor.sceneNodeVisitBounds = { _ in display }
    cursor.beginResponse(generation: context.generation)
    let caption = "First, notice the tiny egg on this leaf."
    let speaking = cursor.beginNarration(text: caption, context: context, nativeSpeech: true)
    #expect(speaking)
    cursor.updateNarration(
      .init(
        token: UUID(), context: context, kind: .range, observedUptime: 1,
        revealedUTF16End: caption.utf16.count))
    let started = cursor.visitSceneNode(authority: first, point: CGPoint(x: 210, y: 240))
    #expect(started)
    let deadline = ContinuousClock.now + .seconds(3)
    while cursor.snapshot.bodyCenter.x > 215 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(15))
    }
    if ProcessInfo.processInfo.environment["OPENCOMPANION_OFFSCREEN_CURSOR"] == "1" {
      // Sample the settled contact ring and the actual caption on owned layers.
      try await Task.sleep(for: .milliseconds(250))
      let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      let output = root.appendingPathComponent(".build/cursor-acceptance")
        .appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      try await cursor.exportSnapshot(to: output.appendingPathComponent("teaching-contact.png"))
    }
    let previous = cursor.snapshot.bodyCenter
    #expect(previous.x < 215)
    cursor.prepareSceneTransition(context: context, focusID: second.focusID)
    cursor.cancelSceneNodeVisit(authority: first)
    #expect(cursor.sceneNodeVisitAuthority == nil)
    let accepted = cursor.visitSceneNode(authority: second, point: CGPoint(x: 375, y: 230))
    #expect(accepted && cursor.sceneNodeVisitAuthority == second)
    #expect(cursor.snapshot.text == caption)
    #expect(abs(cursor.snapshot.bodyCenter.x - previous.x) < 1)
    cursor.cancelSceneNodeVisit(authority: first)
    #expect(cursor.sceneNodeVisitAuthority == second)
    cursor.cancel(generation: context.generation)
    #expect(cursor.sceneNodeVisitAuthority == nil && cursor.snapshot.following)
  }

  @Test func streamingGapKeepsOnlyThePaintedPositionUntilPointerMoves() async throws {
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    let display = CGRect(x: 0, y: 0, width: 1_200, height: 800)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    let document = SceneDocument(id: "lesson", nodes: [
      SceneNode(id: "part", kind: .rectangle, width: 80, height: 40, fill: "#55BBEE")
    ])
    model.scene = document
    model.busy = true
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    let authority = try SceneFocusAuthority.make(
      presentationLease: UUID(), generation: context.generation, beatID: context.narrationID,
      document: document, focusID: "part")
    cursor.sceneNodeVisitBounds = { _ in display }
    cursor.pointerMoved(to: CGPoint(x: 920, y: 450))
    cursor.beginResponse(generation: context.generation)
    let started = cursor.beginNarration(text: "A component.", context: context, nativeSpeech: true)
    let accepted = cursor.visitSceneNode(authority: authority, point: CGPoint(x: 210, y: 240))
    #expect(started && accepted)
    let deadline = ContinuousClock.now + .seconds(3)
    while abs(cursor.snapshot.bodyCenter.x - 210) > 20 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(15))
    }
    #expect(abs(cursor.snapshot.bodyCenter.x - 210) < 20)
    cursor.finishNarration(context: context)
    #expect(cursor.sceneNodeVisitAuthority == nil)
    let held = cursor.snapshot.bodyCenter
    try await Task.sleep(for: .milliseconds(500))
    #expect(abs(cursor.snapshot.bodyCenter.x - held.x) < 1)
    cursor.pointerMoved(to: CGPoint(x: 970, y: 450))
    let resumed = ContinuousClock.now + .seconds(2)
    while cursor.snapshot.bodyCenter.x < 850 && ContinuousClock.now < resumed {
      try await Task.sleep(for: .milliseconds(15))
    }
    #expect(cursor.snapshot.bodyCenter.x > 850)
  }

  @Test func contactRingTracksTheRotatedTipAndClearsOnCancellation() throws {
    let view = CursorCompanionView(frame: CGRect(x: 0, y: 0, width: 120, height: 100))
    view.update(
      phase: .speaking, text: "", level: 0, bodyPoint: CGPoint(x: 50, y: 50),
      bubbleFrame: .zero, rotation: 0.7, reduceMotion: false, emphasis: .still)
    let ring = try #require(view.layer?.sublayers?.first { $0.name == "cursor.scene.contact" })
    let tip = try #require(view.submittedBodyTip)
    #expect(!ring.isHidden)
    #expect(hypot(ring.position.x - tip.x, ring.position.y - tip.y) < 0.001)
    view.reset()
    #expect(ring.isHidden)
  }

  @Test func returningFromAnExclusionWakesTheFollowerWithoutPaintingARevokedFlight() throws {
    let model = AppModel(acceptanceMode: true)
    let display = try #require(NSScreen.main).frame
    let notch = CGRect(x: display.midX - 25, y: display.maxY - 28, width: 50, height: 28)
    let outside = CGPoint(x: display.midX, y: display.midY)
    let evidence = ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: ProcessInfo.processInfo.systemUptime,
      displayID: 1, foregroundPID: 42, foregroundName: "Public fixture",
      screenRect: display, image: Data(), semanticText: "")
    model.evidence = evidence
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(),
      exclusionFrames: { [notch] }, guidanceForegroundPID: { 42 })
    defer {
      cursor.shutdown()
      model.stop()
    }
    cursor.pointerMoved(to: outside)
    cursor.beginResponse(generation: model.taskGeneration, isGuidance: true)
    _ = cursor.guide(
      target: .init(
        x: 0.2, y: 0.3, width: 0.2, height: 0.1, instruction: "Select", label: "Select",
        shape: "ellipse", advanceOn: "click"),
      evidence: evidence, generation: model.taskGeneration)
    #expect(!cursor.snapshot.following && cursor.snapshot.visible)
    cursor.pointerMoved(to: CGPoint(x: notch.midX, y: notch.midY))
    #expect(!cursor.snapshot.visible && !cursor.snapshot.displayLinkRunning)
    model.evidence = nil
    cursor.pointerMoved(to: outside)
    let resumed = cursor.snapshot
    #expect(resumed.following && resumed.visible && resumed.displayLinkRunning)
    #expect(abs(resumed.bodyCenter.x - outside.x - 17) < 0.0001)
    #expect(abs(resumed.bodyCenter.y - outside.y + 22) < 0.0001)
  }

  @Test func guidanceRequiresExplicitCaptionEntryAndKeepsRangesBesideFlight() throws {
    let model = AppModel(acceptanceMode: true)
    model.configuration.speechEnabled = false
    let evidence = ScreenEvidence(
      frameID: UUID(), revision: 1,
      capturedAt: ProcessInfo.processInfo.systemUptime, displayID: 1, foregroundPID: 424_242,
      foregroundName: "Public authored fixture",
      screenRect: .init(x: 0, y: 0, width: 800, height: 600),
      image: Data(), semanticText: "")
    model.evidence = evidence
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false,
      preferences: .init(), guidanceForegroundPID: { 424_242 })
    defer {
      cursor.shutdown()
      model.stop()
    }
    cursor.beginResponse(generation: model.taskGeneration, isGuidance: true)
    _ = cursor.guide(
      target: .init(
        x: 0.2, y: 0.3, width: 0.2, height: 0.1,
        instruction: "Select the menu", label: "Menu", shape: "ellipse", advanceOn: "click"),
      evidence: evidence, generation: model.taskGeneration)
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    let ordinary = cursor.beginNarration(
      text: "Select the menu", context: context, nativeSpeech: true)
    let accepted = cursor.beginGuidanceNarration(
      text: "Select the menu", context: context, nativeSpeech: true)
    #expect(!ordinary && accepted && cursor.snapshot.text.isEmpty)
    let token = UUID()
    cursor.updateNarration(
      .init(
        token: token, context: context, kind: .started,
        observedUptime: 10, revealedUTF16End: 0))
    cursor.updateNarration(
      .init(
        token: token, context: context, kind: .range,
        observedUptime: 11, revealedUTF16End: 6))
    #expect(cursor.snapshot.text == "Select" && !cursor.snapshot.following)
    cursor.finishNarration(context: context)
    #expect(cursor.snapshot.text == "Select the menu")
    model.stop()
    cursor.cancel(generation: model.taskGeneration)
    cursor.updateNarration(
      .init(
        token: token, context: context, kind: .range,
        observedUptime: 12, revealedUTF16End: 15))
    #expect(cursor.snapshot.text.isEmpty)
  }

  @Test func ordinaryExplanationDoesNotAcquireTheGuidanceCaptionCapability() {
    let model = AppModel(acceptanceMode: true)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init())
    defer {
      cursor.shutdown()
      model.stop()
    }
    cursor.beginResponse(generation: model.taskGeneration)
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    let guidance = cursor.beginGuidanceNarration(
      text: "Guide", context: context, nativeSpeech: false)
    let ordinary = cursor.beginNarration(text: "Explain", context: context, nativeSpeech: false)
    #expect(!guidance && ordinary)
  }

  @Test func silentLabelIsShownOnceAndAClippedOrSpokenAnswerKeepsItsCaption() {
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    let display = CGRect(x: 0, y: 0, width: 800, height: 600)
    let evidence = ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: ProcessInfo.processInfo.systemUptime,
      displayID: 1, foregroundPID: 42, foregroundName: "Public fixture",
      screenRect: display, image: Data(), semanticText: "")
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    model.stop()
    let stopped = model.taskGeneration
    let current = model.beginResponseGeneration(
      .init(route: .screenGuidance, includesExistingNotebook: false))
    #expect(current > stopped)
    model.busy = true
    model.evidence = evidence
    cursor.beginResponse(generation: current, isGuidance: true)
    let target = ProviderTarget(
      x: 0.2, y: 0.2, width: 0.1, height: 0.1, instruction: "Open menu", label: "Open menu",
      shape: "roundedRectangle", advanceOn: "manual")
    _ = cursor.guide(target: target, evidence: evidence, generation: current)
    let context = VoiceNarrationContext(generation: current, narrationID: UUID())
    #expect(
      !cursor.beginGuidanceNarration(
        text: target.instruction, context: context, nativeSpeech: false))
    #expect(cursor.snapshot.text.isEmpty && !cursor.snapshot.following)
    #expect(
      cursor.beginGuidanceNarration(text: target.instruction, context: context, nativeSpeech: true))
    let clipped = GuidanceAnnotationLayout(
      target: CGRect(x: 160, y: 120, width: 80, height: 60),
      label: CGRect(x: 160, y: 180, width: 24, height: 24))
    _ = cursor.guide(
      target: target, evidence: evidence, generation: current, annotationLayout: clipped)
    #expect(
      cursor.beginGuidanceNarration(
        text: target.instruction, context: .init(generation: current, narrationID: UUID()),
        nativeSpeech: false))
  }
}
