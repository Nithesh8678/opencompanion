import CompanionCore
import CompanionStore
import Foundation
import Testing

@testable import OpenCompanion

@Suite @MainActor struct DrawingReplayTests {
  private let first =
    ##"{"type":"scene","title":"Two shapes","nodes":[{"id":"box","kind":"rectangle","width":80,"height":50,"fill":"#56aabb"}],"narration":"First a rectangle.","focusID":"box"}"##
  private let second =
    ##"{"type":"scene","title":"Finished shapes","nodes":[{"id":"dot","kind":"ellipse","width":28,"height":28,"fill":"#cc9944"}],"narration":"Then a dot.","focusID":"dot"}"##
  private let spatial =
    ##"{"type":"scene","title":"Blue sphere","nodes":[{"id":"ball","kind":"mesh","fill":"#4488cc","spatial3D":{"geometry":{"type":"sphere","radius":1,"segments":24}}}]}"##

  private func decode(_ text: String) throws -> ProviderUnit {
    try JSONDecoder().decode(ProviderUnit.self, from: Data(text.utf8))
  }

  private func waitFor(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
  }

  private func send(_ text: String, to model: AppModel) async throws {
    model.input = text
    model.send()
    try await waitFor { !model.busy }
    try #require(model.error == nil)
  }

  @Test func legacyReplayWithoutNoteFieldsStillDecodes() async throws {
    let question = UUID()
    let answer = UUID()
    let document = try ProviderSceneBoundary.applying(
      decode(first), to: SceneDocument(), baseRevision: 0)
    let snapshot = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document))
    let payload: [String: Any] = [
      "questionID": question.uuidString, "answerID": answer.uuidString,
      "steps": [["first": ["_0": snapshot, "focusID": "box", "narration": "Rectangle."]]],
    ]
    let bytes = try JSONSerialization.data(withJSONObject: payload)
    let beats = try await DrawingReplay.playback(bytes, questionID: question, answerID: answer)
    #expect(beats.count == 1)
    #expect(beats.first?.document == document)
    #expect(beats.first?.note == nil)
  }

  @Test func writingOnlyBeatsReuseGeometryAndReplayInTeachingOrder() async throws {
    let model = AppModel(
      acceptanceMode: true,
      responseStream: { _, emit, _ in
        let writing = try decode(
          #"{"type":"scene","note":{"slot":1,"title":"Area","text":"Width × height"},"focusID":"box"}"#)
        try await emit(writing)  // No current illustration yet.
        try await emit(try decode(first))
        try await emit(writing)
        try await emit(writing)  // Duplicate.
        var next = try decode(second)
        next.note = LessonNote(slot: 2, title: "Contrast", text: "A circle has no corners")
        try await emit(next)
      })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    var frames: [ExplanationPresentation] = []
    model.onExplanationPresentationChanged = { [weak model] frame in
      frames.append(frame)
      model?.acknowledgeExplanationRenderSubmitted(frame)
    }
    model.onNarrationCaptionStarted = { _, _, _ in false }
    try await send("Draw a 2D diagram of two shapes", to: model)
    try await waitFor { !model.presentingExplanation }
    let expected = frames
    try #require(expected.count == 3)
    #expect(expected.map { $0.notes.map(\.slot) } == [[], [1], [1, 2]])
    #expect(expected[0].document == expected[1].document)
    #expect(expected[1].beatID != expected[0].beatID)
    #expect(expected[2].document.revision == expected[1].document.revision + 1)
    #expect(model.messages.contains { $0.text == "Width × height" })
    let answer = try #require(model.messages.last)
    try #require(answer.drawing != nil)
    frames = []
    await model.replayDrawing(messageID: answer.id)?.value
    try await waitFor { !model.presentingExplanation }
    #expect(frames.map(\.notes) == expected.map(\.notes))
    #expect(frames.map(\.document) == expected.map(\.document))
  }

  @Test func eachAnswerReplaysItsOwnStepsAndNeverSendsHistoryAttachments() async throws {
    var inputs: [ReasoningTurnInput] = []
    let model = AppModel(
      acceptanceMode: true,
      responseStream: { input, emit, _ in
        inputs.append(input)
        switch input.responsePolicy.requiredVisual {
        case .diagram2D:
          try await emit(try decode(first))
          try await emit(ProviderUnit(type: "text", text: "Now add a second shape."))
          try await emit(try decode(second))
        case .spatial3D: try await emit(try decode(spatial))
        case nil: try await emit(ProviderUnit(type: "text", text: "Hello."))
        }
      })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    var presentations: [ExplanationPresentation] = []
    var captions: [String] = []
    model.onExplanationPresentationChanged = { [weak model] presentation in
      presentations.append(presentation)
      model?.acknowledgeExplanationRenderSubmitted(presentation)
    }
    model.onNarrationCaptionStarted = { text, _, _ in
      captions.append(text)
      return false
    }
    try await send("Draw a 2D diagram of two shapes", to: model)
    let flat = try #require(model.messages.last)
    let expected = presentations
    let originalCaptions = captions
    #expect(expected.count == 2 && originalCaptions.count == 3)
    #expect(flat.drawing != nil && model.messages.dropLast().allSatisfy { $0.drawing == nil })
    try await send("Create a 3D model of a sphere", to: model)
    let sphere = try #require(model.messages.last)
    #expect(sphere.text == "Blue sphere" && sphere.drawing != nil)
    try await send("Hello", to: model)
    #expect(model.messages.last?.drawing == nil)
    #expect(inputs.last?.messages.contains(where: { $0.id == flat.id }) == true)
    #expect(inputs.flatMap(\.messages).allSatisfy { $0.drawing == nil })
    let transcript = model.messages.map(\.id)
    let notebook = model.scene
    model.input = "Unsent question"
    model.playTime = 9
    presentations = []
    captions = []
    await model.replayDrawing(messageID: flat.id)?.value
    try await waitFor { !model.presentingExplanation }
    #expect(presentations.map(\.document) == expected.map(\.document))
    #expect(presentations.map(\.focusID) == ["box", "dot"])
    #expect(presentations.first?.beatID != expected.first?.beatID)
    #expect(captions == originalCaptions)
    #expect(inputs.count == 3 && model.messages.map(\.id) == transcript)
    #expect(model.input == "Unsent question" && model.scene == notebook && model.playTime == 9)
    await model.replayDrawing(messageID: sphere.id)?.value
    #expect(model.explanationPresentation?.document == notebook)
    model.stop()
    #expect(model.replayedDrawingID == nil && model.explanationPresentation == nil)
  }

  @Test func reopenedConversationRetainsAReplayUntilDeletion() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "drawing-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try LocalStore(url: folder.appendingPathComponent("library.sqlite"))
    let writer = AppModel(
      acceptanceMode: true, store: store,
      responseStream: { _, emit, _ in
        try await emit(try decode(spatial))
      })
    writer.configuration.speechEnabled = false
    try await send("Create a 3D model of a sphere", to: writer)
    await writer.persistConversation()
    let expected = try #require(writer.scene)
    writer.stop()
    let rows = try await store.records(includeConversationPayloads: false)
    let row = try #require(rows.first)
    #expect(row.payload == nil)
    let reader = AppModel(acceptanceMode: true, store: store)
    await reader.openRecord(row)?.value
    let answer = try #require(reader.messages.last)
    #expect(reader.scene == nil && reader.explanationPresentation == nil)
    await reader.replayDrawing(messageID: answer.id)?.value
    #expect(reader.explanationPresentation?.document == expected && reader.scene == nil)
    await reader.deleteRecord(row.id)?.value
    #expect(reader.messages.isEmpty && reader.explanationPresentation == nil)
    #expect(reader.replayDrawing(messageID: answer.id) == nil)
    #expect(try await store.records().isEmpty)
  }

  @Test func interruptionRevokesQueuedBeatsAndLateAcknowledgments() async throws {
    let model = AppModel(
      acceptanceMode: true,
      responseStream: { _, emit, _ in
        try await emit(try decode(first))
        try await emit(try decode(second))
      })
    model.configuration.speechEnabled = false
    try await send("Draw a 2D diagram of two shapes", to: model)
    let id = try #require(model.messages.last?.id)
    await model.replayDrawing(messageID: id)?.value
    let firstBeat = try #require(model.explanationPresentation)
    model.acknowledgeExplanationRenderSubmitted(firstBeat)
    model.newConversation()
    model.acknowledgeExplanationRenderSubmitted(firstBeat)
    try await Task.sleep(for: .milliseconds(320))
    #expect(model.explanationPresentation == nil && model.replayedDrawingID == nil)
    #expect(!model.presentingExplanation && model.messages.isEmpty)
  }

  @Test func failedTurnAndDamagedHistoryKeepTheirTextWithoutReplay() async throws {
    let model = AppModel(
      acceptanceMode: true,
      responseStream: { _, emit, _ in
        try await emit(try decode(first))
        throw ProviderError.message("Interrupted fixture")
      })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.input = "Draw a 2D diagram of two shapes"
    model.send()
    try await waitFor { !model.busy }
    #expect(model.error != nil && model.messages.last?.text == "First a rectangle.")
    #expect(model.messages.allSatisfy { $0.drawing == nil })
    let legacy: [[String: Any]] = [
      ["id": UUID().uuidString, "role": "user", "text": "Old question"],
      [
        "id": UUID().uuidString, "role": "assistant", "text": "Old answer", "drawing": "bad base64",
      ],
      [
        "id": UUID().uuidString, "role": "assistant", "text": "Another answer",
        "drawing": Data("{}".utf8).base64EncodedString(),
      ],
    ]
    let lines = try await DrawingReplay.restoreTranscript(
      JSONSerialization.data(withJSONObject: legacy))
    #expect(lines.map(\.text) == ["Old question", "Old answer", "Another answer"])
    #expect(lines.allSatisfy { $0.drawing == nil })
  }
}
