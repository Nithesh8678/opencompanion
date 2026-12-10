import AVFoundation
import CompanionCore
import Foundation
import Testing

@testable import OpenCompanion

@Suite @MainActor struct AppModelExplanationPlaybackTests {
  @Test func separateSpeechVisitsTheRenderedLabelsWithoutRepublishingTheScene() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    var visits: [ExplanationPresentation] = []
    model.onExplanationFocusStarted = { _, point in visits.append(point) }
    let nodes = [
      SceneNode(id: "source", kind: .text, text: "1. Reservoir"),
      SceneNode(id: "sink", kind: .text, text: "Outlet"),
    ]
    try model.accept(
      ProviderUnit(type: "scene", nodes: nodes, focusID: "source"),
      generation: model.taskGeneration, expectedEvidence: nil)
    let visible = try #require(model.explanationPresentation)
    let text = "💧 Water leaves the reservoir and reaches the outlet."
    try model.accept(
      ProviderUnit(type: "text", text: text), generation: model.taskGeneration, expectedEvidence: nil)
    #expect(visits.isEmpty)
    model.acknowledgeExplanationRenderSubmitted(visible)
    let queued = try #require(fixture.updates.first { $0.kind == .enqueued })
    #expect(visits.map(\.focusID) == ["source"])
    fixture.deliver(.started, index: 0, token: queued.token)
    let outlet = (text as NSString).range(of: "outlet")
    fixture.deliver(.range(location: outlet.location, length: outlet.length), index: 0, token: queued.token)
    #expect(visits.map(\.focusID) == ["source", "sink"])
    #expect(model.explanationPresentation == visible)
    let authority = try SceneFocusAuthority.make(
      presentationLease: UUID(), generation: visible.generation, beatID: queued.context.narrationID,
      document: visible.document, focusID: "sink")
    #expect(model.explanationFocusIsCurrent(authority))
    model.stop()
    model.advanceExplanationFocus(queued.context, revealedUTF16End: text.utf16.count)
    #expect(!model.explanationFocusIsCurrent(authority) && visits.count == 2)
  }

  @Test func teachingFlightCoalescesFastWordsAndDropsCancelledCues() async throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    var visits: [String] = []
    model.onExplanationFocusStarted = { _, presentation in
      if let id = presentation.focusID { visits.append(id) }
    }
    let nodes = ["source", "channel", "sink"].map { SceneNode(id: $0, kind: .text, text: $0) }
    let line = "Source, channel, sink, then source."
    try model.accept(
      ProviderUnit(type: "scene", nodes: nodes, narration: line, focusID: "source"),
      generation: model.taskGeneration, expectedEvidence: nil)
    let visible = try #require(model.explanationPresentation)
    model.acknowledgeExplanationRenderSubmitted(visible)
    let context = try #require(fixture.updates.first?.context)
    func protect(_ id: String) throws {
      let authority = try SceneFocusAuthority.make(
        presentationLease: UUID(), generation: context.generation, beatID: context.narrationID,
        document: visible.document, focusID: id)
      model.protectTeachingLanding(authority, until: ProcessInfo.processInfo.systemUptime + 0.07)
    }
    try protect("source")
    for name in ["channel", "sink", "channel"] {
      let range = (line as NSString).range(of: name)
      model.advanceExplanationFocus(context, revealedUTF16End: NSMaxRange(range))
    }
    #expect(visits == ["source"])
    let deadline = ContinuousClock.now + .seconds(2)
    while visits.count < 2 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(15))
    }
    #expect(visits == ["source", "sink"])
    try protect("sink")
    model.advanceExplanationFocus(context, revealedUTF16End: line.utf16.count)
    model.stop()
    try await Task.sleep(for: .milliseconds(120))
    #expect(visits == ["source", "sink"])
  }

  @Test func captionCuesRespectBoundariesAmbiguityAndUTF16Offsets() throws {
    let document = try SceneDocument(nodes: [
      SceneNode(id: "left", kind: .text, text: "Valve"),
      SceneNode(id: "right", kind: .text, text: "Valve"),
      SceneNode(id: "long", kind: .text, text: "02. Valve stem"),
      SceneNode(id: "port", kind: .text, text: "Port"),
    ]).validated()
    let text = "🧭 Transport through the valve. Valve stem, then port."
    var tour = NarratedPointing(document: document, text: text, initial: nil)
    let start = (text as NSString).range(of: "Valve stem").location
    let early = tour.advance(to: start, in: document)
    #expect(!early)
    let stem = tour.advance(to: start + 1, in: document)
    #expect(stem)
    #expect(tour.target == "long")
    let port = tour.advance(to: text.utf16.count, in: document)
    #expect(port)
    #expect(tour.target == "port")
    let stale = tour.advance(to: start, in: document)
    #expect(!stale)
  }

  @Test func generatedLabelsLeadIntoSpeechAndResolveBackToNamedParts() throws {
    let document = try SceneDocument(nodes: [
      SceneNode(id: "board", kind: .rectangle, width: 140, height: 64,
        accessibilityLabel: "Processor"),
      SceneNode(id: "caption", kind: .text, text: "Stage 1: Processor (CPU)"),
      SceneNode(id: "channel", kind: .text, text: "Data bus — carries bytes"),
      SceneNode(id: "cache", kind: .text, text: "Cache"),
    ]).validated()
    let text = "🖥 Start at the processor. Follow the data bus to the caches."
    var tour = NarratedPointing(document: document, text: text, initial: nil)
    #expect(tour.target == "board")
    let bus = (text as NSString).range(of: "data bus").location
    let before = tour.advance(to: bus, in: document)
    #expect(!before && tour.target == "board")
    let moved = tour.advance(to: bus + 1, in: document)
    #expect(moved && tour.target == "channel")
    let finished = tour.advance(to: text.utf16.count, in: document)
    #expect(finished && tour.target == "cache")
  }

  @Test func generatedSpatialLabelsSupportAbbreviationsAndPrintedSubscripts() throws {
    let nodes: [SceneNode] = [
      .init(id: "one", kind: .mesh, spatial3D: .init(geometry: .sphere(radius: 0.5))),
      .init(id: "two", kind: .mesh, spatial3D: .init(geometry: .sphere(radius: 0.5))),
      .init(id: "first", kind: .text, width: 180, height: 42, text: "Adenosine triphosphate (ATP)",
        spatial3D: .init(labelAnchor: .init(targetID: "one"))),
      .init(id: "second", kind: .text, width: 120, height: 42, text: "CO₂",
        spatial3D: .init(labelAnchor: .init(targetID: "two"))),
    ]
    let document = try SceneDocument(nodes: nodes).validated()
    let text = "ATP stores energy. Now look at CO2."
    var tour = NarratedPointing(document: document, text: text, initial: nil)
    #expect(tour.target == "one")
    let moved = tour.advance(to: text.utf16.count, in: document)
    #expect(moved && tour.target == "two")
  }

  @Test func ambiguousShortNamesAndDelayedMentionsDoNotLaunchAnEarlyFlight() throws {
    let document = try SceneDocument(nodes: [
      SceneNode(id: "a", kind: .text, text: "Lens — front"),
      SceneNode(id: "b", kind: .text, text: "Lens — rear"),
      SceneNode(id: "c", kind: .text, text: "Sensor"),
    ]).validated()
    let text = "Each lens bends incoming rays toward the sensor."
    var tour = NarratedPointing(document: document, text: text, initial: nil)
    #expect(tour.target == nil)
    let early = tour.advance(to: 12, in: document)
    #expect(!early && tour.target == nil)
    let moved = tour.advance(to: text.utf16.count, in: document)
    #expect(moved && tour.target == "c")
  }

  @Test func partFocusStartsAfterItsRenderAndEndsBeforeTheNextPartNarration() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    var starts: [(VoiceNarrationContext, ExplanationPresentation)] = []
    var ends: [VoiceNarrationContext] = []
    model.onExplanationFocusStarted = { starts.append(($0, $1)) }
    model.onExplanationFocusEnded = { ends.append($0) }
    try fixture.accept(1, narration: "First public block.", focusID: "part-1")
    let first = try #require(model.explanationPresentation)
    try fixture.accept(2, narration: "Second public block.", focusID: "part-2")
    #expect(first.focusID == "part-1" && starts.isEmpty)
    model.acknowledgeExplanationRenderSubmitted(first)
    #expect(starts.count == 1 && starts[0].1.focusID == "part-1")
    let authority = try SceneFocusAuthority.make(
      presentationLease: UUID(), generation: first.generation, beatID: first.beatID,
      document: first.document, focusID: "part-1")
    #expect(model.explanationFocusIsCurrent(authority))
    let queued = try #require(fixture.updates.first { $0.kind == .enqueued })
    fixture.deliver(.started, index: 0, token: queued.token)
    fixture.deliver(.finished, index: 0, token: queued.token)
    #expect(ends == [starts[0].0] && starts.count == 1)
    #expect(!model.explanationFocusIsCurrent(authority))
    let second = try #require(model.explanationPresentation)
    #expect(second.focusID == "part-2")
    model.acknowledgeExplanationRenderSubmitted(second)
    #expect(starts.count == 2 && starts[1].1.focusID == "part-2")
    model.stop()
    #expect(ends == starts.map { $0.0 })
    #expect(!model.explanationFocusIsCurrent(authority))
  }

  @Test func textFallbackOwnsItsDeclaredPartUntilActualCaptionCompletion() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.onNarrationCaptionStarted = { _, _, _ in true }
    var started: VoiceNarrationContext?
    var ended: VoiceNarrationContext?
    model.onExplanationFocusStarted = { context, _ in started = context }
    model.onExplanationFocusEnded = { ended = $0 }
    try fixture.accept(1, narration: "Public block.", focusID: "part-1")
    model.acknowledgeExplanationRenderSubmitted(try #require(model.explanationPresentation))
    let context = try #require(started)
    #expect(ended == nil && fixture.utterances.isEmpty && model.presentingExplanation)
    model.completeExplanationCaption(context: context)
    #expect(ended == context && !model.presentingExplanation)
  }

  @Test func invalidFocusCannotPublishItsSceneOrNarration() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    try fixture.accept(1, narration: "First public block.")
    let canonical = model.scene
    let messages = model.messages.map(\.id)
    #expect(throws: (any Error).self) {
      try fixture.accept(2, narration: "Invalid focused block.", focusID: "not-in-scene")
    }
    #expect(model.scene == canonical && model.messages.map(\.id) == messages)
    #expect(fixture.utterances.isEmpty)
  }

  @Test func nativeFinishKeepsItsFocusUntilWritingSettlesAndStopCancelsTheWait() async throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    var pending = true
    model.lessonWritingPending = { pending }
    var finished: [VoiceNarrationContext] = []
    model.onNarrationCaptionFinished = { finished.append($0) }
    try fixture.accept(1, narration: "First public block.")
    let first = try #require(model.explanationPresentation)
    try fixture.accept(2, narration: "Second public block.")
    model.acknowledgeExplanationRenderSubmitted(first)
    let queued = try #require(fixture.updates.first)
    fixture.deliver(.started, index: 0, token: queued.token)
    fixture.deliver(.finished, index: 0, token: queued.token)
    #expect(finished.isEmpty && model.explanationPresentation == first)
    pending = false
    model.lessonPenReleased(queued.context)
    try await Task.sleep(for: .milliseconds(100))
    #expect(finished.isEmpty && model.explanationPresentation == first)
    let deadline = ContinuousClock.now + .seconds(2)
    while finished.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
    }
    #expect(finished == [queued.context])
    let second = try #require(model.explanationPresentation)
    try #require(second.beatID != first.beatID)
    pending = true
    model.acknowledgeExplanationRenderSubmitted(second)
    let next = try #require(fixture.updates.last { $0.kind == .enqueued })
    fixture.deliver(.started, index: 1, token: next.token)
    fixture.deliver(.finished, index: 1, token: next.token)
    model.stop()
    pending = false
    try await Task.sleep(for: .milliseconds(600))
    #expect(finished == [queued.context])
  }

  @Test func silentLessonAlsoWaitsForThePenBeforeTheNextVisual() async throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.onNarrationCaptionStarted = { _, _, _ in false }
    var pending = true
    model.lessonWritingPending = { pending }
    try fixture.accept(1, narration: "The source.")
    let first = try #require(model.explanationPresentation)
    try fixture.accept(2, narration: "The outlet.")
    model.acknowledgeExplanationRenderSubmitted(first)
    #expect(model.explanationPresentation == first)
    #expect(fixture.utterances.isEmpty)
    pending = false
    let deadline = ContinuousClock.now + .seconds(2)
    while model.explanationPresentation == first && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(model.explanationPresentation?.document.revision == 2)
  }

  @Test func stalledWritingHasABoundedDeadline() {
    let model = AppModel(acceptanceMode: true)
    defer { model.stop() }
    let context = VoiceNarrationContext(generation: model.taskGeneration, narrationID: UUID())
    model.lessonWritingPending = { true }
    #expect(model.holdLessonCompletion(context, at: 1))
    #expect(model.holdLessonCompletion(context, at: 20))
    #expect(!model.holdLessonCompletion(context, at: 25))
  }

  @Test func canonicalTransactionsCanAdvanceWhileNativePresentationWaitsForSpeech() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    try fixture.accept(1, narration: "First public block.")
    let first = try #require(model.explanationPresentation)
    try fixture.accept(2, narration: "Second public block.")
    #expect(model.scene?.revision == 2 && model.scene?.nodes.count == 2)
    #expect(model.explanationDisplayDocument == first.document)
    #expect(fixture.utterances.isEmpty && model.presentingExplanation)

    model.acknowledgeExplanationRenderSubmitted(first)
    #expect(fixture.utterances.count == 1)
    let queued = try #require(fixture.updates.first { $0.kind == .enqueued })
    fixture.deliver(.started, index: 0, token: queued.token)
    fixture.deliver(.range(location: 0, length: 5), index: 0, token: queued.token)
    #expect(model.explanationPresentation == first)
    fixture.deliver(.finished, index: 0, token: queued.token)
    let second = try #require(model.explanationPresentation)
    #expect(second.beatID != first.beatID && second.document == model.scene)
    #expect(fixture.utterances.count == 1)
    model.acknowledgeExplanationRenderSubmitted(first)
    #expect(fixture.utterances.count == 1)
    model.acknowledgeExplanationRenderSubmitted(second)
    #expect(fixture.utterances.count == 2)
    let queued2 = try #require(fixture.updates.last { $0.kind == .enqueued })
    fixture.deliver(.started, index: 1, token: queued2.token)
    fixture.deliver(.finished, index: 1, token: queued2.token)
    #expect(!model.presentingExplanation)
    #expect(model.scene == second.document && model.explanationDisplayDocument == second.document)
    #expect(model.messages.map(\.text) == ["First public block.", "Second public block."])
  }

  @Test func stopRetainsOnlyLastReleasedVisualAndRejectsLateSpeechAndRenderReceipts() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    try fixture.accept(1, narration: "First public block.")
    let first = try #require(model.explanationPresentation)
    model.acknowledgeExplanationRenderSubmitted(first)
    let queued = try #require(fixture.updates.first)
    try fixture.accept(2, narration: "Second public block.")
    let canonical = model.scene
    model.stop()
    fixture.deliver(.finished, index: 0, token: queued.token)
    model.acknowledgeExplanationRenderSubmitted(first)
    model.completeExplanationCaption(context: queued.context)
    #expect(model.scene == canonical)
    #expect(model.explanationDisplayDocument == first.document)
    #expect(fixture.utterances.count == 1 && !model.presentingExplanation)
    #expect(!model.voice.hasPendingSpeech)
  }

  @Test func speechOffRequiresExplicitLocalCaptionCompletion() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    model.configuration.speechEnabled = false
    var captions: [(VoiceNarrationContext, Bool)] = []
    model.onNarrationCaptionStarted = { _, context, native in
      captions.append((context, native))
      return true
    }
    try fixture.accept(1, narration: "First public block.")
    let first = try #require(model.explanationPresentation)
    model.acknowledgeExplanationRenderSubmitted(first)
    try fixture.accept(2, narration: "Second public block.")
    #expect(captions.count == 1 && !captions[0].1 && fixture.utterances.isEmpty)
    #expect(model.explanationPresentation == first)
    model.completeExplanationCaption(context: captions[0].0)
    let second = try #require(model.explanationPresentation)
    #expect(second.document == model.scene && captions.count == 1)
    model.acknowledgeExplanationRenderSubmitted(second)
    #expect(captions.count == 2)
    model.completeExplanationCaption(context: captions[0].0)
    #expect(model.presentingExplanation)
    model.completeExplanationCaption(context: captions[1].0)
    #expect(!model.presentingExplanation)
  }

  @Test func lostSurfaceRevokesSpeechAndPendingPartsWithoutErasingCanonicalContent() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    try fixture.accept(1, narration: "First public block.")
    let first = try #require(model.explanationPresentation)
    model.acknowledgeExplanationRenderSubmitted(first)
    let queued = try #require(fixture.updates.first)
    try fixture.accept(2, narration: "Second public block.")
    let canonical = model.scene
    model.explanationSurfaceBecameUnavailable(documentID: "unrelated-surface")
    #expect(model.presentingExplanation && model.voice.hasPendingSpeech)
    model.explanationSurfaceBecameUnavailable(documentID: first.document.id)
    fixture.deliver(.finished, index: 0, token: queued.token)
    #expect(!model.presentingExplanation && !model.voice.hasPendingSpeech)
    #expect(model.scene == canonical && model.explanationDisplayDocument == first.document)
    #expect(fixture.utterances.count == 1)
  }

  @Test func sameRevisionUserEditInvalidatesPendingSnapshotsAndKeepsTheEdit() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    try fixture.accept(1, narration: "First public block.")
    let first = try #require(model.explanationPresentation)
    model.acknowledgeExplanationRenderSubmitted(first)
    let queued = try #require(fixture.updates.first)
    try fixture.accept(2, narration: "Second public block.")
    var edited = try #require(model.scene)
    edited.title = "User edit at the same revision"
    let oldGeneration = model.taskGeneration
    model.scene = edited
    fixture.deliver(.finished, index: 0, token: queued.token)
    #expect(!model.presentingExplanation && !model.voice.hasPendingSpeech)
    #expect(model.scene == edited && model.explanationPresentation == nil)
    #expect(fixture.utterances.count == 1)
    #expect(throws: CancellationError.self) {
      try model.accept(
        ProviderUnit(type: "text", text: "Stale future narration."), generation: oldGeneration,
        expectedEvidence: nil)
    }
    #expect(throws: CancellationError.self) { try fixture.accept(3, narration: "Stale part.") }
    #expect(model.scene == edited)
  }

  @Test func queueAndNarrationRejectionHappenBeforeCanonicalPublication() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    for index in 1...ExplanationPlayback.maximumPendingBeats {
      try fixture.accept(index, narration: "Public block \(index).")
    }
    let canonical = model.scene
    let messages = model.messages
    #expect(throws: ExplanationPlaybackError.beatCapacity) {
      try fixture.accept(65, narration: "Too many pending parts.")
    }
    #expect(model.scene == canonical && model.messages.map(\.id) == messages.map(\.id))
    #expect(throws: (any Error).self) {
      try fixture.accept(66, narration: String(repeating: "a", count: 32_001))
    }
    #expect(model.scene == canonical && fixture.utterances.isEmpty)
  }

  @Test func unavailableVoiceDoesNotConsumeDedupeBeforeSuccessfulAdmission() throws {
    let fixture = Fixture()
    let model = fixture.model
    defer { model.stop() }
    for _ in 0..<24 { _ = model.voice.speak("Public occupied voice queue.") }
    try fixture.accept(1, narration: "Public repeated paragraph.")
    model.acknowledgeExplanationRenderSubmitted(try #require(model.explanationPresentation))
    #expect(!model.presentingExplanation)
    model.voice.stop()
    try fixture.accept(2, narration: "Public repeated paragraph.")
    model.acknowledgeExplanationRenderSubmitted(try #require(model.explanationPresentation))
    #expect(model.voice.hasPendingSpeech && fixture.utterances.count == 25)
    #expect(fixture.updates.filter { $0.kind == .enqueued }.count == 1)
  }

  @MainActor private final class Fixture {
    private final class Driver {
      var utterances: [AVSpeechUtterance] = []
    }
    private let driver = Driver()
    var utterances: [AVSpeechUtterance] { driver.utterances }
    var updates: [VoiceUtteranceUpdate] = []
    let model: AppModel

    init() {
      let driver = self.driver
      let voice = VoiceService(nativeSpeak: { driver.utterances.append($0) }, nativeStop: {})
      model = AppModel(acceptanceMode: true, voice: voice)
      model.configuration.speechEnabled = true
      model.onExplanationNarrationEvent = { [weak self] update in self?.updates.append(update) }
      model.configureResponseOutput(.init(route: .notebook, includesExistingNotebook: false))
    }

    func accept(_ index: Int, narration: String, focusID: String? = nil) throws {
      var object: [String: Any] = [
        "type": "scene", "narration": narration,
        "nodes": [["id": "part-\(index)", "kind": "rectangle", "width": 20, "height": 20]],
      ]
      if let focusID { object["focusID"] = focusID }
      let unit = try JSONDecoder().decode(
        ProviderUnit.self,
        from: JSONSerialization.data(withJSONObject: object))
      try model.accept(unit, generation: model.taskGeneration, expectedEvidence: nil)
    }

    func deliver(_ event: VoiceSpeechEvent, index: Int, token: UUID) {
      model.voice.acceptSpeechEvent(
        event, utteranceID: ObjectIdentifier(utterances[index]), token: token,
        observedUptime: ProcessInfo.processInfo.systemUptime)
    }
  }
}
