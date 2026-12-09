import AppKit
import CompanionCore
import Foundation
import Testing

@testable import OpenCompanion

@Suite struct IllustratedLessonTests {
  private func lesson(_ text: String, after previous: String? = nil, context: String = "")
    -> IllustratedLesson?
  {
    let policy = ResponsePolicy.resolve(
      text: text, screenGuidanceEnabled: true, hasPreviousTopic: previous != nil)
    let history = [previous, text].compactMap { $0 }.map { ChatLine(role: "user", text: $0) }
    return IllustratedLesson.match(
      history: history, policy: policy, context: context, hasImage: false)
  }

  @Test func usesTheIllustrationOnlyForACompatibleOverview() {
    #expect(lesson("Generate a butterfly lifecycle") == .monarch)
    #expect(lesson("Explain the life cycle of a butterfly") == .monarch)
    #expect(lesson("Show me the lifecycle of a butterfly visually in 3D") == .monarch)
    #expect(lesson("Now in three D please", after: "Explain the butterfly life cycle") == .monarch)
    #expect(lesson("Now in three D please", after: "Explain a water wheel") == nil)
    #expect(lesson("Create a 2D diagram of the butterfly lifecycle") == nil)
    #expect(lesson("Generate an image of the butterfly life cycle") == nil)
    #expect(lesson("Generate a butterfly lifecycle in Spanish") == nil)
    #expect(lesson("Generate a butterfly lifecycle", context: "Use these notes") == nil)
    #expect(lesson("Show the butterfly lifecycle, text only") == nil)
    #expect(lesson("Show the swallowtail butterfly lifecycle in 3D") == nil)
    #expect(lesson("How do I create a butterfly lifecycle in this app?") == nil)
  }

  /// A real app-owned tray and the production caption clock. No screen capture,
  /// external app lookup, microphone, global event monitor or provider is needed.
  @MainActor
  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_TEST_MOUNTED_LESSON"] == "1"))
  func mountedLessonPointsThroughTheWholeCycle() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main)
    let model = AppModel(
      acceptanceMode: true, guidanceForegroundPID: { 42 },
      responseStream: { _, _, _ in Issue.record("Unexpected model request") })
    model.configuration.speechEnabled = false
    let overlay = ExplanationOverlay(model: model, observeOrbitInput: false) { model.stop() }
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (screen.frame, 42))
    defer {
      model.stop()
      overlay.dismiss()
      cursor.shutdown()
    }
    cursor.pointerMoved(to: CGPoint(x: screen.frame.midX, y: screen.frame.midY))
    model.onCursorResponseStarted = { cursor.beginResponse(generation: $0, isGuidance: $1) }
    model.onCursorCancelled = { cursor.cancel(generation: $0) }
    model.onSceneReady = { [weak model] in
      if let doc = model?.explanationDisplayDocument { overlay.show(document: doc, on: screen) }
    }
    model.onNarrationCaptionStarted = {
      cursor.beginNarration(text: $0, context: $1, nativeSpeech: $2)
    }
    model.onNarrationCaptionFinished = { cursor.finishNarration(context: $0) }
    cursor.onNarrationCaptionCompleted = { [weak model] in
      model?.completeExplanationCaption(context: $0)
    }
    cursor.onNarrationReveal = { [weak model] in
      model?.advanceExplanationFocus($0, revealedUTF16End: $1)
    }
    model.onExplanationFocusStarted = { context, frame in
      cursor.prepareSceneTransition(context: context, focusID: frame.focusID)
      overlay.beginSceneFocus(context: context, presentation: frame)
    }
    model.onExplanationFocusEnded = { overlay.endSceneFocus(context: $0) }
    cursor.sceneNodeVisitBounds = { [weak overlay] in overlay?.sceneNodeVisitBounds(authority: $0) }
    overlay.onSceneFocusPoint = { [weak cursor] in
      _ = cursor?.visitSceneNode(authority: $0, point: $1)
    }
    overlay.onSceneFocusEnded = { [weak cursor] in cursor?.cancelSceneNodeVisit(authority: $0) }
    var visited: [String] = []
    model.input = "Show me the lifecycle of a butterfly visually in 3D"
    model.send()
    let deadline = ContinuousClock.now + .seconds(55)
    while (model.busy || model.presentingExplanation) && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
      if let id = cursor.sceneNodeVisitAuthority?.focusID,
        let point = cursor.sceneNodeVisitTargetPoint,
        cursor.snapshot.visible, !cursor.snapshot.text.isEmpty,
        hypot(cursor.snapshot.bodyCenter.x - point.x, cursor.snapshot.bodyCenter.y - point.y) < 28,
        visited.last != id
      {
        visited.append(id)
        print("Narrated cursor reached", id)
      }
    }
    #expect(model.error == nil && !model.busy && !model.presentingExplanation)
    #expect(
      visited == ["monarch-egg", "monarch-larva", "monarch-pupa", "monarch-adult", "monarch-egg"])
  }

  @MainActor @Test func actualTurnTeachesFourStagesInOrderAndSavesReplay() async throws {
    let model = AppModel(
      acceptanceMode: true, screenGuidanceEnabled: { true },
      responseStream: { _, _, _ in Issue.record("A standard illustration should work offline") })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.setGuidanceModeArmed(true)
    var frames: [ExplanationPresentation] = []
    var narration: [(VoiceNarrationContext, String)] = []
    var visits: [String] = []
    let start = ContinuousClock.now
    model.onExplanationPresentationChanged = { [weak model] frame in
      if frames.isEmpty { print("First local scene admitted after \(start.duration(to: .now))") }
      frames.append(frame)
      model?.acknowledgeExplanationRenderSubmitted(frame)
    }
    model.onNarrationCaptionStarted = { words, context, _ in
      narration.append((context, words))
      return true
    }
    model.onExplanationFocusStarted = { _, frame in
      if let id = frame.focusID { visits.append(id) }
    }
    model.input = "Generate a butterfly lifecycle"
    model.send()
    let deadline = ContinuousClock.now + .seconds(8)
    while model.busy && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(model.error == nil && !model.busy)
    #expect(model.messages.last?.drawing != nil)
    for index in 0..<4 {
      try #require(frames.count == index + 1 && narration.count == index + 1)
      let (context, words) = narration[index]
      #expect(visits.last == frames[index].focusID)
      model.advanceExplanationFocus(context, revealedUTF16End: words.utf16.count)
      model.completeExplanationCaption(context: context)
    }
    #expect(frames.map(\.document.revision) == [1, 2, 3, 4])
    #expect(Set(frames.compactMap(\.focusID)).count == 4)
    #expect(!model.presentingExplanation)
    #expect(model.scene == frames.last?.document)
  }
}
