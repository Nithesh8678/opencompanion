import AppKit
import CompanionCore
import Foundation
import Testing

@testable import OpenCompanion

@Suite struct IllustratedLessonTests {
  // A deliberately unrelated provider payload proves the prompt cannot select local artwork.
  @MainActor private static let stream: ReasoningTurnStream = { input, emit, _ in
    #expect(input.messages.last?.text.lowercased().contains("butterfly") == true)
    for index in 0..<4 {
      try await emit(TeachingFixture.step(index))
    }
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
      responseStream: Self.stream)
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
    cursor.onSceneNodeVisitEnded = { [weak overlay] authority, reason in
      if reason == .hostBoundsUnavailable { overlay?.reconcileSceneFocus(authority: authority) }
    }
    cursor.lessonBoardFrames = { [weak overlay] in overlay?.lessonFrames ?? [] }
    overlay.onWritingPoint = { [weak cursor] in cursor?.writeLesson(at: $0, generation: $1) }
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
      visited == ["part0", "part1", "part2", "part3"])
  }

  @MainActor @Test func actualTurnTeachesFourStagesInOrderAndSavesReplay() async throws {
    let model = AppModel(
      acceptanceMode: true, screenGuidanceEnabled: { true },
      responseStream: Self.stream)
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.setGuidanceModeArmed(true)
    var frames: [ExplanationPresentation] = []
    var narration: [(VoiceNarrationContext, String)] = []
    var visits: [String] = []
    let start = ContinuousClock.now
    model.onExplanationPresentationChanged = { [weak model] frame in
      if frames.isEmpty { print("First fixture scene admitted after \(start.duration(to: .now))") }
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

enum TeachingFixture {
  static func step(_ index: Int) -> ProviderUnit {
    let id = "part" + String(index)
    let x = Double(index % 2) * 2 - 1
    let y = 1 - Double(index / 2) * 2
    let node = SceneNode(
      id: id, kind: .mesh, fill: "#5AC1D6",
      spatial3D: .init(
        transform: .init(position: .init(x: x, y: y, z: 0)),
        geometry: .sphere(radius: 0.42)))
    return ProviderUnit(
      type: "scene", title: "Provider test", nodes: [node],
      narration: "Look at this newly added part of the arrangement.", focusID: id)
  }
}

@MainActor
struct IllustrationRepairTests {
  @Test func rejectsBadGeometryThenContinuesWithoutReplayingTheFirstStep() async throws {
    var attempts = 0
    let model = AppModel(
      acceptanceMode: true,
      responseStream: { input, emit, _ in
        attempts += 1
        if attempts == 1 {
          try await emit(TeachingFixture.step(0))
          let bad = SceneNode(
            id: "bad", kind: .mesh, spatial3D: .init(geometry: .sphere(radius: -1)))
          try await emit(ProviderUnit(type: "scene", nodes: [bad]))
        } else {
          #expect(input.messages.last?.text.contains("part0") == true)
          try await emit(TeachingFixture.step(1))
        }
      })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.onExplanationPresentationChanged = { [weak model] in
      model?.acknowledgeExplanationRenderSubmitted($0)
    }
    model.input = "Show me a rotating assembly in 3D"
    model.send()
    let deadline = ContinuousClock.now + .seconds(5)
    while model.busy && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(attempts == 2)
    #expect(model.error == nil)
    #expect(model.scene?.revision == 2)
    #expect(model.scene?.nodes.map(\.id) == ["part0", "part1"])
    #expect(model.messages.filter { $0.role == "user" }.count == 1)
  }

  @Test func retriesOnceAndNeverRetriesCancellationOrStaleRevisions() async throws {
    var attempts = 0
    let model = AppModel(
      acceptanceMode: true,
      responseStream: { _, _, _ in
        attempts += 1
        throw ProviderError.message(ProviderError.invalidLine)
      })
    defer { model.stop() }
    model.input = "Draw a 2D diagram of a pulley"
    model.send()
    let deadline = ContinuousClock.now + .seconds(5)
    while model.busy && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(attempts == 2)
    #expect(model.error != nil)
    let input = ReasoningTurnInput(
      messages: [], context: "", image: nil, scene: nil,
      responsePolicy: .init(route: .notebook, includesExistingNotebook: false))
    #expect(input.repairing(CancellationError(), admitted: nil) == nil)
    #expect(
      input.repairing(CoreError.revisionConflict(expected: 2, received: 1), admitted: nil) == nil)
    #expect(input.repairing(ProviderError.message("Offline"), admitted: nil) == nil)
  }
}
