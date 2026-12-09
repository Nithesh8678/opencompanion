import AppKit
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
