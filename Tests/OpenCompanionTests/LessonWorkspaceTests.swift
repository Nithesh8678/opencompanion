import AppKit
import CompanionCore
import Testing

@testable import OpenCompanion

/// Real, nonactivating AppKit windows with entirely local lesson content.
/// Exercise native hit testing and control actions without posting system input.
@MainActor @Suite(.serialized) struct LessonWorkspaceTests {
  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_TEST_MOUNTED_LESSON"] == "1"))
  func dockedReplySurvivesNotchHoverUntilClearAndRejectsLateOutput() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main)
    let area = screen.visibleFrame
    let dock = CGRect(x: area.midX - 110, y: area.maxY - 34, width: 220, height: 34)
    let workspace = LessonWorkspace(observeOrbitInput: false)
    workspace.positionClear(below: dock)
    let answer = "Light bends at the boundary."
    var turns = 0
    let model = AppModel(
      acceptanceMode: true, guidanceForegroundPID: { 42 },
      responseStream: { _, emit, preview in
        turns += 1
        if turns > 1 { try await Task.sleep(for: .seconds(5)) }
        try await preview(.init(unitID: 0, text: answer, isComplete: true))
        try await emit(.init(type: "text", text: answer))
      })
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), workspace: workspace,
      exclusionFrames: { [dock] })
    defer {
      workspace.clear()
      cursor.shutdown()
      model.stop()
    }
    model.configuration.speechEnabled = false
    model.onCursorResponseStarted = { cursor.beginResponse(generation: $0, isGuidance: $1) }
    model.onCursorTextPreview = { cursor.accept($1, generation: $0) }
    model.onCursorCancelled = { cursor.cancel(generation: $0) }
    cursor.setReduceMotionForAcceptance(false)
    let parked = CGPoint(x: dock.midX, y: dock.midY)
    cursor.pointerMoved(to: parked)
    #expect(!cursor.snapshot.visible && workspace.clearFrame == nil)
    model.input = "What is refraction?"
    model.send()
    let until = ContinuousClock.now + .seconds(4)
    while (model.busy || cursor.snapshot.text != answer) && ContinuousClock.now < until {
      try await Task.sleep(for: .milliseconds(20))
    }
    let owner = model.taskGeneration
    try #require(cursor.snapshot.visible && cursor.snapshot.text == answer)
    cursor.pointerMoved(to: CGPoint(x: area.midX, y: area.midY))
    cursor.pointerMoved(to: parked)
    // Outlive the standalone preview's old 3.5 second dismissal timer.
    try await Task.sleep(for: .seconds(4))
    let clear = try #require(workspace.clearFrame)
    #expect(workspace.frames.isEmpty && cursor.snapshot.visible)
    #expect(cursor.snapshot.bodyCenter.y < clear.minY)
    #expect(cursor.snapshot.text == answer && !cursor.snapshot.displayLinkRunning)
    let panel = try #require(NSApp.windows.first {
      $0.isVisible && $0.identifier?.rawValue == "org.opencompanion.explanation.clear"
    })
    let button = try #require(panel.contentView?.subviews.compactMap { $0 as? NSButton }.first)
    let sent = button.sendAction(button.action, to: button.target)
    #expect(sent && workspace.clearFrame == nil && !cursor.snapshot.visible)
    cursor.beginResponse(generation: owner)
    _ = cursor.accept(.init(unitID: 2, text: "Late", isComplete: true), generation: owner)
    cursor.pointerMoved(to: CGPoint(x: area.midX, y: area.midY))
    #expect(!cursor.snapshot.visible && workspace.clearFrame == nil)
    #expect(model.messages.last?.text == answer)
    model.input = "What is reflection?"
    model.send()
    try #require(model.busy && cursor.snapshot.visible && workspace.clearFrame != nil)
    workspace.clear()
    #expect(!model.busy && !cursor.snapshot.visible && workspace.clearFrame == nil)
  }

  @Test func placesNewCardsInFreeSpaceOnTheRequestedDisplay() {
    let display = CGRect(x: -1440, y: -320, width: 1440, height: 900)
    let first = CGRect(x: -640, y: -296, width: 620, height: 420)
    let otherScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    #expect(LessonWorkspace.place(first, in: display, avoiding: [otherScreen]) == first)
    let next = LessonWorkspace.place(first, in: display, avoiding: [first])
    #expect(display.contains(next))
    #expect(next.size == first.size)
    #expect(!next.intersects(first))
    let crowded = LessonWorkspace.place(first, in: display, avoiding: [display])
    #expect(display.contains(crowded))
    #expect(crowded.minX != first.minX && crowded.maxY != first.maxY)
  }

  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_TEST_MOUNTED_LESSON"] == "1"))
  func independentWindowControlsAndOneClearAcrossTurns() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main)
    let initial = Set(NSApp.windows.map { ObjectIdentifier($0) })
    @MainActor func visible(_ suffix: String) -> [NSWindow] {
      NSApp.windows.filter {
        !initial.contains(ObjectIdentifier($0)) && $0.isVisible
          && $0.identifier?.rawValue == "org.opencompanion." + suffix
      }
    }
    let workspace = LessonWorkspace(observeOrbitInput: false)
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    defer {
      workspace.clear()
      model.stop()
    }
    // Dispatch through AppKit without performClick's nested tracking loop,
    // which can stop the Swift Testing helper's main run loop on macOS.
    func click(_ button: NSButton) {
      let sent = button.sendAction(button.action, to: button.target)
      #expect(sent)
    }
    let lever = BuiltInLessons.lever()
    model.scene = lever
    let overlay = workspace.show(document: lever, on: screen, model: model)
    let diagram = try #require(visible("explanation.visual").first)
    let canvas = try #require(diagram.lessonContent as? RetainedCanvasView)
    let header = try #require(canvas.subviews.compactMap { $0 as? LessonWindowChrome }.first)
    let lights = header.subviews.compactMap { $0 as? NSButton }.sorted {
      $0.frame.minX < $1.frame.minX
    }
    try #require(lights.count == 3)
    #expect(!diagram.canBecomeKey && !diagram.ignoresMouseEvents)
    #expect(diagram.collectionBehavior.contains(.canJoinAllSpaces))
    for light in lights {
      let center = CGPoint(x: light.bounds.midX, y: light.bounds.midY)
      let point = light.convert(center, to: canvas.superview)
      #expect(canvas.hitTest(point) === light)
    }

    // Use the same geometry handlers as a header drag and a corner drag.
    header.move(to: diagram.frame.offsetBy(dx: -65, dy: 40))
    let moved = diagram.frame
    header.resize(from: moved, by: CGPoint(x: -30, y: 20))
    let placed = diagram.frame
    #expect(placed.width < moved.width && placed.height < moved.height)
    #expect(placed.minX == moved.minX && placed.maxY == moved.maxY)
    click(lights[1])
    #expect(diagram.isVisible && diagram.frame.height == LessonWindowChrome.height)
    click(lights[1])
    #expect(diagram.frame == placed)
    click(lights[2])
    #expect(diagram.frame != placed)
    click(lights[2])
    #expect(diagram.frame == placed)

    overlay.boards.present(
      [
        LessonNote(slot: 1, title: "Force", text: "A longer arm needs less force."),
        LessonNote(slot: 2, title: "Distance", text: "The effort travels farther."),
      ], beside: placed, visibleFrame: screen.visibleFrame, animated: false)
    let firstNote = try #require(visible("explanation.board.1").first)
    let secondNote = try #require(visible("explanation.board.2").first)
    #expect(workspace.frames.count == 3)
    let noteFrames = overlay.boards.frames

    let image = try #require(
      NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil))
    let shown = workspace.present(image: image, title: "Light source", on: screen)
    #expect(shown)
    let picture = try #require(visible("picture").first)
    let imageHeader = try #require(
      picture.lessonContent?.subviews.compactMap { $0 as? LessonWindowChrome }.first)
    let imageView = try #require(
      picture.lessonContent?.subviews.compactMap { $0 as? NSImageView }.first)
    for window in [diagram, firstNote, secondNote, picture] {
      let glass = try #require(window.contentView as? LessonGlass)
      #expect(glass.matchesDisplaySettings)
      #expect(window.alphaValue == 1)
    }
    #expect(imageHeader.title == "Light source")
    #expect(!imageHeader.frame.intersects(imageView.frame))
    let previous = model.taskGeneration
    model.stop()
    let circuit = BuiltInLessons.circuit()
    model.scene = circuit
    _ = workspace.show(document: circuit, on: screen, model: model)
    // Let queued model publishers reconcile before checking retained windows.
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.taskGeneration > previous)
    #expect(diagram.isVisible && diagram.frame == placed)
    #expect(canvas.renderedDocumentID == lever.id)
    #expect(picture.isVisible)
    #expect(visible("explanation.visual").count == 2)
    #expect(overlay.boards.frames == noteFrames)
    #expect(workspace.frames.count == 5)
    #expect(visible("explanation.clear").count == 1)
    let clear = try #require(visible("explanation.clear").first)
    let notchScreen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? screen
    #expect(abs(clear.frame.midX - notchScreen.frame.midX) <= 1)
    #expect(clear.frame.maxY <= notchScreen.visibleFrame.maxY)
    let expanded = CGRect(
      x: notchScreen.frame.midX - 160, y: notchScreen.visibleFrame.maxY - 175,
      width: 320, height: 175)
    workspace.positionClear(below: expanded)
    #expect(clear.frame.maxY < expanded.minY)
    workspace.positionClear(below: nil)
    #expect(!clear.canBecomeKey && !clear.ignoresMouseEvents)

    click(lights[0])
    #expect(!diagram.isVisible && picture.isVisible)
    #expect(workspace.current?.isVisible(documentID: circuit.id) == true)
    #expect(firstNote.isVisible && secondNote.isVisible)
    #expect(workspace.frames.count == 4)
    let remaining = try #require(visible("explanation.clear").first)
    let button = try #require(remaining.contentView?.subviews.compactMap { $0 as? NSButton }.first)
    click(button)
    try await Task.sleep(for: .milliseconds(100))
    #expect(workspace.frames.isEmpty)
    #expect(visible("explanation.visual").isEmpty)
    #expect(!firstNote.isVisible && !secondNote.isVisible)
    #expect(visible("picture").isEmpty)
    #expect(visible("explanation.clear").isEmpty)
    #expect(model.scene == circuit)
  }

  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_TEST_MOUNTED_LESSON"] == "1"))
  func clearDuringStreamingRevokesTheLessonBeforeLaterPartsCanMount() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main)
    let workspace = LessonWorkspace(observeOrbitInput: false)
    let model = AppModel(
      acceptanceMode: true, guidanceForegroundPID: { 42 },
      responseStream: { _, emit, _ in
        try await emit(TeachingFixture.step(0))
        try await Task.sleep(for: .seconds(3))
        try await emit(TeachingFixture.step(1))
      })
    defer {
      workspace.clear()
      model.stop()
    }
    model.configuration.speechEnabled = false
    model.onSceneReady = { [weak model] in
      guard let model, let document = model.explanationDisplayDocument else { return }
      workspace.show(document: document, on: screen, model: model)
    }
    model.input = "Explain how a lever works visually in 3D"
    model.send()
    let deadline = ContinuousClock.now + .seconds(4)
    while workspace.frames.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(workspace.clearFrame != nil && model.busy)
    let generation = model.taskGeneration
    workspace.clear()
    try await Task.sleep(for: .milliseconds(160))
    #expect(model.taskGeneration > generation)
    #expect(!model.busy && !model.presentingExplanation)
    #expect(workspace.frames.isEmpty && workspace.clearFrame == nil)
    #expect(model.scene?.nodes.contains { $0.id == "part1" } != true)
  }
}
