import AppKit
import CompanionCore
import Testing

@testable import OpenCompanion

/// Explicitly opt in on a logged-in Mac. Each case uses a managed Codex turn and may request one correction.
/// Uses fixed prompts and app-owned views. OPENCOMPANION_LIVE_SPEECH=1 also plays native speech.
/// No desktop capture, personal conversation history, microphone or global input.
@MainActor
@Suite(
  .serialized,
  .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_LIVE_VISUAL_TEST"] == "1"))
struct LiveVisualTeachingTests {
  private struct Example {
    let id: String
    let prompt: String
    let format: RequestedVisual
    var canvases: Int? = nil
  }

  @Test func generatedLessonsReachVisibleParts() async throws {
    let env = ProcessInfo.processInfo.environment
    let executable =
      env["OPENCOMPANION_CODEX_EXECUTABLE"]
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex")
      .path
    let examples = [
      Example(
        id: "butterfly", prompt: "Show me the lifecycle of a butterfly visually in 3D.",
        format: .spatial3D),
      Example(
        id: "gear", prompt: "Explain how two gears transfer motion in 3D.", format: .spatial3D),
      Example(
        id: "water", prompt: "Teach me the water cycle with a 2D diagram.", format: .diagram2D),
      Example(
        id: "eclipse", prompt: "Show me why a solar eclipse casts two kinds of shadow in 3D.",
        format: .spatial3D),
      Example(
        id: "boards",
        prompt:
          "Explain a lever in 3D using three canvases. Draw the lever, write the principle on the second canvas and a worked numerical example on the third.",
        format: .spatial3D, canvases: 3),
      Example(
        id: "pair",
        prompt:
          "Teach me refraction with a 2D diagram. Use two canvases, one for the drawing and one for key relationships.",
        format: .diagram2D, canvases: 2),
      Example(
        id: "single",
        prompt: "Explain the parts of a right triangle in one 2D diagram on a single canvas.",
        format: .diagram2D, canvases: 1),
    ].filter {
      env["OPENCOMPANION_VISUAL_CASE"] == nil || env["OPENCOMPANION_VISUAL_CASE"] == $0.id
    }
    try #require(!examples.isEmpty, "Unknown OPENCOMPANION_VISUAL_CASE")
    let account = try await CodexProvider().inspect(executable: executable)
    try #require(account.authType == "chatgpt", "Requires managed ChatGPT sign-in")
    _ = NSApplication.shared
    for example in examples {
      do {
        try await run(example, executable: executable)
      } catch {
        Issue.record("Live visual \(example.id) failed: \(error)")
      }
    }
  }

  private func run(_ example: Example, executable: String) async throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".build/live-visual/\(example.id)/\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    print("Live visual evidence: \(root.path)")
    let screen = try #require(NSScreen.main)
    let report = Report(prompt: example.prompt)
    let routing = Routing()
    let adapter = CodexProvider()
    let prepared = ProcessInfo.processInfo.environment["OPENCOMPANION_VISUAL_WARM"] == "1"
      ? UUID() : nil
    if let prepared {
      try await adapter.prepareVoiceSession(executable: executable, sessionID: prepared)
    }
    let model = AppModel(
      acceptanceMode: true, guidanceForegroundPID: { 42 }, screenGuidanceEnabled: { false },
      automaticGuidanceCapture: { _, _, _, _ in
        throw ProviderError.message("Screen access is forbidden in this test.")
      },
      responseStream: { request, unit, preview in
        guard (1...2).contains(request.messages.count),
          request.messages.first?.text == example.prompt,
          request.messages.count == 1
            || request.messages.last?.text.hasPrefix("Finish the original visual request.") == true,
          request.context.isEmpty, request.image == nil, request.scene == nil,
          request.responsePolicy.requiredVisual == example.format
        else { throw ProviderError.message("Expected only the public visual prompt.") }
        report.attempts += 1
        try await adapter.stream(
          executable: executable,
          model: ProcessInfo.processInfo.environment["OPENCOMPANION_VISUAL_MODEL"] ?? "",
          messages: request.messages,
          context: "", image: nil, scene: nil,
          onRouting: { selection in await routing.record(selection.model) },
          onTiming: { event in
            print("Lesson timing", event.stage.rawValue, Int(event.elapsedMS))
            if event.stage == .sessionReused { await routing.reused() }
          },
          onUnit: unit, onText: preview, responsePolicy: request.responsePolicy,
          onRejectedLine: { data in
            try? data.write(to: root.appendingPathComponent("rejected-unit.txt"), options: .atomic)
          }, lessonPreparationID: prepared)
      })
    let nativeSpeech = ProcessInfo.processInfo.environment["OPENCOMPANION_LIVE_SPEECH"] == "1"
    model.configuration.speechEnabled = nativeSpeech
    let workspace = LessonWorkspace(observeOrbitInput: false)
    let dock = CGRect(x: screen.frame.midX - 100, y: screen.frame.maxY - 36, width: 200, height: 36)
    workspace.positionClear(below: dock)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), workspace: workspace,
      exclusionFrames: { [dock] }, guidanceForegroundPID: { 42 })
    defer {
      model.stop()
      workspace.clear()
      cursor.shutdown()
    }
    cursor.pointerMoved(to: CGPoint(x: dock.midX, y: dock.midY))
    model.onCursorResponseStarted = { cursor.beginResponse(generation: $0, isGuidance: $1) }
    model.onCursorCancelled = { cursor.cancel(generation: $0) }
    var writingPoint: CGPoint?
    cursor.lessonBoardFrames = { [weak workspace] in workspace?.frames ?? [] }
    model.onSceneReady = { [weak model, weak cursor] in
      guard let model, let doc = model.explanationDisplayDocument else { return }
      workspace.show(document: doc, on: screen, model: model) { overlay in
        overlay.onWritingPoint = { [weak cursor] point, generation in
          writingPoint = point
          cursor?.writeLesson(at: point, generation: generation)
        }
        overlay.onSceneFocusPoint = { [weak cursor] authority, point in
          let accepted = cursor?.visitSceneNode(authority: authority, point: point) == true
          let event = "projection \(authority.focusID) \(accepted)"
          if report.lastProjection != event {
            report.events.append(event + " at \(report.elapsedSeconds)")
            report.lastProjection = event
          }
        }
        overlay.onSceneFocusEnded = { [weak cursor] in cursor?.cancelSceneNodeVisit(authority: $0) }
      }
    }
    model.onNarrationCaptionStarted = {
      report.narration.append($0)
      return cursor.beginNarration(text: $0, context: $1, nativeSpeech: $2)
    }
    model.onNarrationCaptionUpdate = { update in
      if update.kind == .range { report.speechRanges += 1 }
      cursor.updateNarration(update)
    }
    model.onNarrationCaptionFinished = { cursor.finishNarration(context: $0) }
    cursor.onNarrationCaptionCompleted = { [weak model] in
      model?.completeExplanationCaption(context: $0)
    }
    cursor.onNarrationReveal = { [weak model] in
      model?.advanceExplanationFocus($0, revealedUTF16End: $1)
    }
    model.onExplanationFocusStarted = { context, frame in
      if let id = frame.focusID { report.requested.append(id) }
      cursor.prepareSceneTransition(context: context, focusID: frame.focusID)
      workspace.current?.beginSceneFocus(context: context, presentation: frame)
    }
    model.onExplanationFocusEnded = { workspace.current?.endSceneFocus(context: $0) }
    cursor.sceneNodeVisitBounds = { [weak workspace] in workspace?.current?.sceneNodeVisitBounds(authority: $0) }
    cursor.onSceneNodeVisitEnded = { [weak workspace] authority, reason in
      report.events.append("end \(authority.focusID) \(reason) at \(report.elapsedSeconds)")
      if reason == .hostBoundsUnavailable { workspace?.current?.reconcileSceneFocus(authority: authority) }
    }

    let start = ProcessInfo.processInfo.systemUptime
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    var savedRevision: Int?
    var firstSeen: [Int: Double] = [:]
    model.input = example.prompt
    model.send()
    repeat {
      try await Task.sleep(for: .milliseconds(20))
      report.elapsedSeconds = ProcessInfo.processInfo.systemUptime - start
      report.model = routing.model
      report.failure = model.error
      if let doc = model.scene, savedRevision != doc.revision {
        try encoder.encode(doc).write(
          to: root.appendingPathComponent("scene.json"), options: .atomic)
        savedRevision = doc.revision
        report.labels = doc.nodes.filter { $0.kind == .text }.map(\.text)
        report.nodeCount = doc.nodes.count
      }
      let prefixes = workspace.current?.boards.visiblePrefixes ?? []
      if prefixes != report.notes {
        report.prefixChanges += 1
        report.notes = prefixes
      }
      if let point = writingPoint,
        let window = NSApp.windows.first(where: {
          $0.isVisible && $0.identifier?.rawValue == "org.opencompanion.cursor"
        }), let view = window.contentView as? CursorCompanionView, let tip = view.submittedBodyTip
      {
        let actual = window.convertPoint(toScreen: view.convert(tip, to: nil))
        if hypot(actual.x - point.x, actual.y - point.y) < 12 {
          if workspace.current?.boards.isWriting == true {
            report.boardContacts += 1
          } else {
            report.labelContacts += 1
          }
        }
      }
      let finished = !model.busy && !model.presentingExplanation && workspace.current?.isWriting != true
      let expired = report.elapsedSeconds >= 300
      if expired { report.failure = "Timed out after five minutes." }
      let canvas =
        NSApp.windows.first {
          $0.isVisible && $0.identifier?.rawValue == "org.opencompanion.explanation.visual"
        }?.lessonContent as? RetainedCanvasView
      if let canvas, canvas.renderedDocumentID == model.scene?.id {
        let revision = canvas.renderedDocumentRevision
        if firstSeen[revision] == nil { firstSeen[revision] = report.elapsedSeconds }
        if report.firstTraySeconds == nil { report.firstTraySeconds = report.elapsedSeconds }
        if let arrival = arrival(cursor, canvas: canvas, seconds: report.elapsedSeconds),
          report.landings.last?.target != arrival.target
            || report.landings.last?.revision != revision
        {
          report.landings.append(arrival)
          print("Live visual \(example.id) reached \(arrival.target) at \(arrival.seconds)s")
        }
        if finished || expired
          || (report.rendered.last != revision && !canvas.hasPendingLabelAttachments
            && report.elapsedSeconds - (firstSeen[revision] ?? report.elapsedSeconds) >= 0.45)
        {
          let bitmap = try canvas.explanationSnapshot()
          let png = try #require(bitmap.representation(using: .png, properties: [:]))
          try png.write(to: root.appendingPathComponent("stage-\(revision).png"), options: .atomic)
          if report.rendered.last != revision { report.rendered.append(revision) }
        }
      }
      // Preserve partial output when a later provider unit or native stage fails.
      if finished || expired || report.elapsedSeconds >= report.lastSaved + 1 {
        report.lastSaved = report.elapsedSeconds
        try encoder.encode(report).write(
          to: root.appendingPathComponent("result.json"), options: .atomic)
      }
      if finished || expired { break }
    } while true
    let overlay = try #require(workspace.current)
    let frames = overlay.lessonFrames
    for (index, frame) in frames.enumerated() {
      #expect(screen.visibleFrame.contains(frame))
      #expect(!frames.dropFirst(index + 1).contains(where: { $0.intersects(frame) }))
    }
    for (index, bitmap) in overlay.boards.snapshots().enumerated() {
      let png = try #require(bitmap.representation(using: .png, properties: [:]))
      try png.write(to: root.appendingPathComponent("board-\(index + 1).png"))
    }
    if let count = example.canvases { #expect(frames.count == count) }
    if frames.count > 1 {
      #expect(report.prefixChanges > 5)
      #expect(report.boardContacts > 5)
    }
    #expect(report.labelContacts > 1)
    #expect(report.failure == nil, "\(example.id): \(report.failure ?? "")")
    if prepared != nil { #expect(routing.wasReused) }
    #expect(!report.model.isEmpty, "The prompt must actually reach Codex.")
    let document = try #require(model.scene)
    let drawable = try await example.format.hasDrawable(in: document)
    #expect(drawable)
    #expect(report.rendered.last == document.revision)
    #expect(report.rendered.count >= 2)
    #expect(report.labels.count >= 2)
    #expect(!report.narration.isEmpty)
    if nativeSpeech { #expect(report.speechRanges > 0) }
    #expect(Set(report.landings.map(\.surface)).count >= 2)
    let missed = Set(report.rendered).subtracting(report.landings.map(\.revision))
    #expect(missed.isEmpty, "No verified cursor contact during revisions \(missed.sorted())")
    #expect(cursor.snapshot.visible && workspace.clearFrame != nil)
    workspace.clear()
    #expect(!cursor.snapshot.visible && workspace.frames.isEmpty && workspace.clearFrame == nil)
    #expect(model.messages.contains { $0.drawing != nil })
  }

  /// Compare the submitted glyph tip with the current native projection while
  /// its caption is visible. This measures layer placement, not GPU scanout.
  private func arrival(
    _ cursor: CursorCompanionCoordinator, canvas: RetainedCanvasView, seconds: Double
  ) -> Landing? {
    guard let authority = cursor.sceneNodeVisitAuthority,
      let projection = canvas.currentSceneFocusProjection,
      authority.focusID == projection.targetID,
      authority.documentID == projection.documentID,
      authority.documentRevision == projection.documentRevision,
      authority.generation == projection.generation,
      let window = NSApp.windows.first(where: {
        $0.isVisible && $0.identifier?.rawValue == "org.opencompanion.cursor"
      }), let view = window.contentView as? CursorCompanionView,
      view.visibleCaptionFrame != nil, let tip = view.submittedBodyTip
    else { return nil }
    let point = window.convertPoint(toScreen: view.convert(tip, to: nil))
    let error = hypot(point.x - projection.globalPoint.x, point.y - projection.globalPoint.y)
    guard error <= 3 else { return nil }
    return Landing(
      target: projection.targetID, surface: projection.surfaceNodeID,
      revision: projection.documentRevision, seconds: seconds, errorPoints: error)
  }

  private struct Landing: Encodable {
    let target: String
    let surface: String
    let revision: Int
    let seconds: Double
    let errorPoints: Double
  }

  @MainActor private final class Routing {
    private(set) var wasReused = false
    func reused() { wasReused = true }
    private(set) var model = ""
    func record(_ model: String) { self.model = model }
  }

  private final class Report: Encodable {
    let prompt: String
    var model = ""
    var elapsedSeconds = 0.0
    var lastSaved = -1.0
    var firstTraySeconds: Double?
    var nodeCount = 0
    var speechRanges = 0
    var attempts = 0
    var prefixChanges = 0
    var boardContacts = 0
    var labelContacts = 0
    var notes: [String] = []
    var labels: [String] = []
    var narration: [String] = []
    var requested: [String] = []
    var events: [String] = []
    var lastProjection = ""
    var rendered: [Int] = []
    var landings: [Landing] = []
    var failure: String?
    init(prompt: String) { self.prompt = prompt }
  }
}
