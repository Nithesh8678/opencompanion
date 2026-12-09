import CompanionCore
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import OpenCompanion

/// Host integration with authored acquisition, observation metadata and provider
/// callbacks. These tests perform no capture, OS observation, model, microphone,
/// audio playback, displayed window, or external input.
@Suite @MainActor struct AppModelActiveGuidanceTests {
  @Test(arguments: [ScreenGuidanceContinuationObservation.click, .releaseUnobserved])
  func delayedPageReplacesStalePostClickInferenceWithoutWaiting(
    _ observation: ScreenGuidanceContinuationObservation
  ) async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [
      [voiceMark("Open the album editor.")], [voiceMark("Repeat the stale opener.")],
      [voiceMark("Choose a cover.")],
    ]
    probe.blockedCalls = [1]
    let model = try makeFixture(probe).model
    defer { model.stop(); probe.releaseAll() }
    model.setGuidanceModeArmed(true)
    model.input = "Help me change the album cover"
    model.send()
    try await until { probe.finishedCalls == 1 && !model.busy }
    let request = try #require(model.activeGuidanceRequest)
    let frame = try #require(model.evidence)
    model.continueScreenGuidance(
      request: request, expectedEvidence: ScreenEvidenceIdentity(frame),
      generation: model.taskGeneration, observation: observation)
    try await until { probe.gates[1]?.entered == true }
    let stale = model.taskGeneration
    let scope = try #require(model.activeGuidanceObservationScope)
    probe.replacementImage = try jpeg(red: 1)
    for sequence in 1...4 {
      model.receiveGuidanceObservation(scope: scope, event: event(.visualChange, sequence: UInt64(sequence)))
    }
    try await until { probe.inputs.count == 3 && !model.busy }
    #expect(model.taskGeneration > stale)
    #expect(probe.frames.last?.image == probe.replacementImage)
    #expect(probe.requests.last?.prompt == request.prompt)
    #expect(model.diagnosticEvents.filter { $0["event"] == "guidance.navigation.lateChange" }.count == 1)
    do {
      try await probe.handlers[1](voiceMark("Repeat the stale opener."))
      Issue.record("The delayed page kept an obsolete provider callback.")
    } catch { #expect(error is CancellationError) }
    #expect(model.guidanceSession.workflow?.actions.count == 2)
    #expect(model.error == nil)
  }

  @Test(arguments: [true, false])
  func hiddenReleaseCanOnlyRequestOneFreshCheckInTheSameApp(_ sameApp: Bool) async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Open the editor.")], [voiceMark("Choose a cover.")]]
    let model = try makeFixture(probe).model
    let coordinator = ScreenGuidanceCoordinator(
      model: model, observeInput: false, foregroundPID: { probe.foregroundPID },
      validationPending: { true })
    defer { coordinator.shutdown(); model.stop() }
    model.setGuidanceModeArmed(true)
    model.input = "Help me change the album cover"
    model.send()
    try await until { !model.busy && probe.finishedCalls == 1 }
    let frame = try #require(model.evidence)
    let request = try #require(model.activeGuidanceRequest)
    let target = try #require(probe.replies[0][0].target)
    coordinator.accept(target: target, evidence: frame, generation: model.taskGeneration, request: request)
    let lease = try #require(coordinator.clickObservationLeaseID)
    let rect = try #require(ScreenGuidancePolicy.targetRect(target, in: frame.screenRect))
    let point = CGPoint(x: rect.midX, y: rect.midY)
    let now = ProcessInfo.processInfo.systemUptime
    coordinator.receiveMouseDown(
      at: point, timestamp: now, eventTargetPID: probe.foregroundPID, handlingWindowID: nil, lease: lease)
    for _ in 0..<2 {
      coordinator.receiveMouseUp(
        at: point, timestamp: now, eventTargetPID: sameApp ? probe.foregroundPID : 991,
        handlingWindowID: nil, lease: lease)
    }
    if sameApp { try await until { probe.inputs.count == 2 && !model.busy } }
    #expect(probe.inputs.count == (sameApp ? 2 : 1))
    #expect(model.diagnosticEvents.filter {
      $0["event"] == "guidance.navigation.unverifiedRelease"
    }.count == (sameApp ? 1 : 0))
    #expect(!model.diagnosticEvents.contains { $0["event"] == "guidance.userClick.observed" })
    #expect(model.guidanceSession.workflow?.actions.first?.observation == nil)
    #expect(!coordinator.hasInteractionHandoff)
  }

  @Test func fieldEditsSettleOnceAndRecheckTheOriginalGoalWithoutContinue() async throws {
    let probe = ActiveGuidanceProbe()
    let entry = ProviderUnit(type: "target", target: ProviderTarget(
      x: 0.1, y: 0.1, width: 0.4, height: 0.1, instruction: "Enter the album title.",
      advanceOn: "manual", awaitUser: true))
    probe.replies = [[entry], [voiceMark("Open the cover picker.")]]
    let model = try makeFixture(probe).model
    defer { model.stop() }
    model.setGuidanceModeArmed(true)
    model.input = "Name the album and choose a cover"
    model.send()
    try await until { probe.finishedCalls == 1 && !model.busy }
    let scope = try #require(model.activeGuidanceObservationScope)
    let id = try #require(model.guidanceSession.workflow?.id)
    model.receiveGuidanceObservation(scope: scope, event: event(.focusChanged, sequence: 1))
    // Type beyond the ordinary 1.2 second maximum scene settle interval.
    for i in 2...8 {
      model.receiveGuidanceObservation(scope: scope, event: event(.typing, sequence: UInt64(i)))
      try await Task.sleep(for: .milliseconds(215))
    }
    #expect(probe.inputs.count == 1)
    model.receiveGuidanceObservation(scope: scope, event: event(.visualChange, sequence: 9))
    try await until { probe.finishedCalls == 2 && !model.busy }
    #expect(model.guidanceSession.workflow?.id == id)
    #expect(model.guidanceSession.workflow?.actions.count == 2)
    #expect(model.guidanceSession.workflow?.actions.first?.observation == nil)
    #expect(probe.requests.last?.prompt == "Name the album and choose a cover")
    #expect(probe.frames.first?.frameID != probe.frames.last?.frameID)
    #expect(model.error == nil)
  }

  @Test func stopDuringTypingCancelsThePendingScreenCheck() async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Open a field.")]]
    let model = try makeFixture(probe).model
    model.setGuidanceModeArmed(true)
    model.input = "Help me edit this form"
    model.send()
    try await until { probe.finishedCalls == 1 && !model.busy }
    let scope = try #require(model.activeGuidanceObservationScope)
    model.receiveGuidanceObservation(scope: scope, event: event(.typing, sequence: 1))
    model.stop()
    try await Task.sleep(for: .milliseconds(680))
    #expect(probe.frames.count == 1 && !model.guidanceRuntime.isActive)
  }

  private let voiceGoal = "How do I change the project settings"

  @Test(arguments: [false, true])
  func heldAnalysisIsPrivateUntilFreshReleaseAdmission(_ stillStreaming: Bool) async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Open project settings.")]]
    if stillStreaming { probe.blockedCalls = [0] }
    let (model, id) = try await hold(probe)
    defer { model.stop(); probe.releaseAll() }
    try await until { stillStreaming ? probe.gates[0]?.entered == true : probe.finishedCalls == 1 }
    #expect(model.pushToTalkActive && model.messages.isEmpty)
    #expect(model.evidence == nil && model.guidanceSession.workflow == nil)
    #expect(model.overlay.presentationDiagnostics.isEmpty && probe.nativeSpeechCalls == 0)
    #expect(probe.inputs.first?.image == probe.frames.first?.image)
    let final = voiceGoal + " please guide me step by step"
    release(model, id, final)
    try await until { probe.frames.count == 2 }
    probe.releaseAll()
    try await until { !model.busy }
    #expect(model.error == nil)
    #expect(probe.inputs.count == 1)
    #expect(model.guidanceRuntime.goal == final)
    #expect(model.guidanceSession.workflow?.actions.count == 1)
    #expect(model.evidence?.frameID == probe.frames.last?.frameID)
    #expect(model.diagnosticEvents.contains { $0["event"] == "guidance.early.confirmed" })
  }

  @Test func withoutConsentCaptureAndInferenceWaitForRelease() async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Open project settings.")]]
    let (model, id) = try await hold(probe, consent: false)
    defer { model.stop() }
    try await Task.sleep(for: .milliseconds(600))
    #expect(probe.frames.isEmpty && probe.inputs.isEmpty)
    release(model, id, voiceGoal)
    try await until { probe.finishedCalls == 1 && !model.busy }
    #expect(probe.frames.count == 1 && model.guidanceSession.workflow?.actions.count == 1)
  }

  @Test(arguments: ["correction", "screen", "revoked"])
  func changedReleaseDiscardsHeldMarkAndUsesFreshInference(_ change: String) async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Discard this mark.")], [voiceMark("Use this fresh mark.")]]
    let (model, id) = try await hold(probe)
    defer { model.stop() }
    try await until { probe.finishedCalls == 1 }
    if change == "screen" { probe.replacementImage = try jpeg(red: 1) }
    if change == "revoked" { model.earlyVoiceConsent = { false } }
    let final = change == "correction" ? "How do I change the account settings" : voiceGoal
    release(model, id, final)
    try await until { !model.busy && probe.finishedCalls >= 2 }
    #expect(model.error == nil && probe.inputs.count == 2 && probe.frames.count == 2)
    #expect(probe.inputs.last?.messages.last?.text == final)
    #expect(probe.inputs.last?.image == probe.frames.last?.image)
    #expect(model.guidanceSession.workflow?.actions.count == 1)
    #expect(!model.diagnosticEvents.contains { $0["event"] == "guidance.early.confirmed" })
    #expect(!model.messages.contains { $0.text.contains("Discard this mark") })
  }

  @Test(arguments: [false, true])
  func spokenOptOutPreventsFurtherSharingAndDiscardsAnyHeldResult(_ late: Bool) async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Discard this mark.")]]
    let privateGoal = voiceGoal + " without inspecting my screen?"
    let (model, id) = try await hold(probe, partial: late ? voiceGoal : privateGoal)
    defer { model.stop() }
    if late {
      try await until { probe.finishedCalls == 1 }
      model.voice.acceptTranscript(id: id, text: privateGoal, final: false)
    }
    release(model, id, privateGoal)
    try await until { !model.busy && probe.inputs.last?.responsePolicy.route == .conversation }
    #expect(probe.frames.count == (late ? 1 : 0))
    #expect(probe.inputs.count == (late ? 2 : 1))
    #expect(probe.inputs.last?.image == nil && model.evidence == nil)
    #expect(model.guidanceSession.workflow == nil && model.overlay.presentationDiagnostics.isEmpty)
  }

  @Test(arguments: [false, true])
  func stoppingHeldAnalysisIgnoresLateProviderAndFinalSpeech(_ disarm: Bool) async throws {
    let probe = ActiveGuidanceProbe()
    probe.replies = [[voiceMark("Discard this mark.")]]
    probe.blockedCalls = [0]
    let (model, id) = try await hold(probe)
    defer { model.stop(); probe.releaseAll() }
    try await until { probe.gates[0]?.entered == true }
    if disarm { model.setGuidanceModeArmed(false) } else { model.stop() }
    probe.releaseAll()
    release(model, id, voiceGoal)
    try await until { probe.finishedCalls == 1 }
    #expect(!model.busy && !model.pushToTalkActive && model.messages.isEmpty)
    #expect(model.evidence == nil && model.guidanceSession.workflow == nil)
    #expect(model.overlay.presentationDiagnostics.isEmpty && probe.nativeSpeechCalls == 0)
    #expect(probe.inputs.count == 1 && probe.frames.count == 1)
  }

  private func hold(
    _ probe: ActiveGuidanceProbe, consent: Bool = true, partial: String? = nil
  ) async throws -> (AppModel, UUID) {
    let model = try makeFixture(probe).model
    model.earlyVoiceConsent = { consent }
    model.voice.usesAuthoredRecognition = true
    model.setGuidanceModeArmed(true)
    model.beginPushToTalk()
    let id = try #require(model.voice.authoredSessionID)
    try await until { model.voiceInputState == VoiceInputPhase.listening.label }
    model.voice.acceptTranscript(id: id, text: partial ?? voiceGoal, final: false)
    return (model, id)
  }

  private func release(_ model: AppModel, _ id: UUID, _ final: String) {
    model.endPushToTalk()
    model.voice.acceptTranscript(id: id, text: final, final: true)
  }

  private func voiceMark(_ instruction: String) -> ProviderUnit {
    ProviderUnit(
      type: "target", text: nil, title: nil, nodes: nil, removeIDs: nil,
      target: ProviderTarget(
        x: 0.1, y: 0.1, width: 0.2, height: 0.1, instruction: instruction, advanceOn: "click"))
  }

  @Test func exactNamedClickArmsTheNormalActionWithoutInference() async throws {
    let probe = ActiveGuidanceProbe()
    probe.includeNativeControl = true
    let model = try makeFixture(probe).model
    defer { model.stop() }
    model.setGuidanceModeArmed(true)
    model.input = "Click Public control"
    model.send()
    try await until { !model.busy }
    #expect(model.error == nil)
    #expect(probe.frames.count == 1 && probe.inputs.isEmpty)
    #expect(model.guidanceSession.workflow?.actions.count == 1)
    #expect(model.diagnosticEvents.contains { $0["event"] == "guidance.local.confirmed" })
  }

  @Test func streamedGeometryCannotArmAnActionAndStopRevokesIt() async throws {
    let probe = ActiveGuidanceProbe()
    probe.blockedCalls = [0]
    probe.geometry = ProviderTarget(
      x: 0.2, y: 0.3, width: 0.1, height: 0.1, instruction: "Never narrate this",
      shape: "ellipse", advanceOn: "manual")
    let model = try makeFixture(probe).model
    defer { model.stop(); probe.releaseAll() }
    var shown: [CGRect?] = []
    model.onGuidancePreview = { _, rect in shown.append(rect) }
    model.setGuidanceModeArmed(true)
    model.input = "Guide me through this page"
    model.send()
    try await until { shown.count == 1 }
    #expect(shown[0] != nil)
    #expect(model.guidanceSession.workflow?.actions.isEmpty == true)
    #expect(model.messages.allSatisfy { !$0.text.contains("Never narrate") })
    #expect(probe.nativeSpeechCalls == 0)
    model.stop()
    #expect(shown.count == 2 && shown[1] == nil)
    probe.releaseAll()
    try await until { probe.finishedCalls == 1 }
    #expect(shown.count == 2)
  }

  @Test(arguments: [false, true])
  func armingRoutesAnOrdinaryQuestionWithFreshEvidenceAndRuntimeOwnership(
    _ authoredPTT: Bool
  ) async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    let question = "Can you help me?"
    #expect(
      ResponsePolicy.resolve(text: question, screenGuidanceEnabled: true).route == .conversation)
    model.selectedContext = "UNRELATED_PUBLIC_FILE"
    model.messages = [.init(role: "assistant", text: "This session has no screen access.")]
    model.setGuidanceModeArmed(true)
    try submit(question, authoredPTT: authoredPTT, fixture: fixture, probe: probe)
    let runtimeID = try #require(model.guidanceRuntime.id)
    #expect(model.activeGuidanceRequest?.prompt == question)
    try await until { probe.inputs.count == 1 && !model.busy }

    let frame = try #require(probe.frames.first)
    let input = try #require(probe.inputs.first)
    let scope = try #require(model.activeGuidanceObservationScope)
    #expect(model.guidanceRuntime.id == runtimeID && model.guidanceRuntime.goal == question)
    #expect(model.guidanceRuntime.phase == .awaitingUser && !model.guidanceRuntime.isDirty)
    #expect(scope.foregroundPID == frame.foregroundPID && scope.displayID == frame.displayID)
    #expect(scope.sourceRect == frame.screenRect && scope.windowID == nil)
    #expect(input.responsePolicy.route == .screenGuidance && input.image == frame.image)
    #expect(input.context.contains(frame.semanticText))
    #expect(input.messages.map(\.text) == [question] && input.scene == nil)
    #expect(!input.context.contains("UNRELATED_PUBLIC_FILE"))
    #expect(ScreenEvidenceIdentity(frame).matches(model.evidence))
    #expect(model.error == nil && model.codex == nil && probe.nativeSpeechCalls == 0)
  }

  @Test(arguments: ["prose", "progress", "unchanged"])
  func missingMarkGetsOneFreshSameScopeCheckWithoutAnnouncingSuccess(_ first: String)
    async throws
  {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    let draft = textUnit("Everything is finished.")
    var initial = [draft]
    if first != "prose" {
      initial.append(ProviderUnit(type: "guidanceStatus", guidance: .init(
        status: first == "progress" ? .progress : .unchanged, summary: "The form is open.")))
    }
    probe.replies = [initial, [draft]]
    model.messages = [.init(role: "assistant", text: "UNRELATED_PRIOR_ANSWER")]
    model.setGuidanceModeArmed(true)
    model.input = "How do I create a new table on this screen?"
    model.send()
    try await until { !model.busy }
    try #require(probe.inputs.count == 2 && probe.frames.count == 2)
    #expect(probe.frames[0].frameID != probe.frames[1].frameID)
    #expect(probe.requests[0].id == probe.requests[1].id)
    #expect(probe.requests[0].expires == probe.requests[1].expires)
    #expect(probe.requests[1].step == 1)
    #expect(probe.inputs[1].context.contains(probe.frames[1].semanticText))
    #expect(!probe.inputs[1].context.contains(probe.frames[0].semanticText))
    #expect(probe.inputs[1].messages.last?.text.contains(probe.requests[0].prompt) == true)
    #expect(!probe.inputs[1].messages.contains { $0.text.contains("UNRELATED_PRIOR_ANSWER") })
    #expect(model.messages.filter { $0.role == "user" }.count == 1)
    #expect(!model.messages.contains { $0.text == draft.text })
    #expect(model.guidanceSession.workflow?.phase == .needsAttention)
    #expect(model.guidanceRuntime.isActive)
    #expect(model.error == nil)
  }

  @Test func onlyStructuredCompletionEndsTheReplannedGuide() async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    let proof = "The saved project appears in the list."
    probe.replies = [
      [ProviderUnit(type: "guidanceStatus", guidance: .init(status: .progress, summary: "Saving"))],
      [ProviderUnit(type: "guidanceStatus", guidance: .init(status: .complete, summary: proof))],
    ]
    model.setGuidanceModeArmed(true)
    model.input = "Guide me through saving the project"
    model.send()
    try await until { !model.busy }
    #expect(probe.inputs.count == 2)
    #expect(model.guidanceSession.workflow?.phase == .modelReportedComplete)
    #expect(model.guidanceSession.workflow?.checks.last?.verification == nil)
    #expect(model.messages.last?.text == proof)
    #expect(!model.guidanceRuntime.isActive)
  }

  @Test func ordinaryScreenReadingCanStillAnswerInProse() async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    probe.replies = [[textUnit("The page describes a public project.")]]
    model.setGuidanceModeArmed(true)
    model.input = "Summarize the text on this screen"
    model.send()
    try await until { !model.busy }
    #expect(probe.frames.count == 1)
    #expect(model.messages.last?.text == "The page describes a public project.")
  }

  @Test func expiryRefreshKeepsTheRequestDeadlineAndRejectsStaleCallbacks() async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { !model.busy }
    let generation = model.taskGeneration
    model.guidanceMarkExpired(generation: generation)
    try await until { !model.busy }
    model.guidanceMarkExpired(generation: generation)
    try #require(probe.requests.count == 2)
    #expect(probe.requests[0].expires == probe.requests[1].expires)
    #expect(probe.requests[0].id == probe.requests[1].id)
    #expect(probe.frames[0].frameID != probe.frames[1].frameID)
    #expect(model.error == nil)
    probe.foregroundPID += 1
    model.guidanceMarkExpired(generation: model.taskGeneration)
    #expect(!model.guidanceRuntime.isActive)
    #expect(probe.requests.count == 2)
  }

  @Test func expiryCannotSendPixelsFromAnotherDisplay() async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { !model.busy }
    probe.displayID = 8
    model.guidanceMarkExpired(generation: model.taskGeneration)
    try await until { !model.busy }
    #expect(probe.frames.count == 2)
    #expect(probe.inputs.count == 1)
    #expect(model.error != nil)
  }

  @Test func explicitClarificationKeepsTheGuideOpenWithoutAnotherCapture() async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    let question = "Which account should I highlight?"
    probe.replies = [[
      ProviderUnit(type: "guidanceStatus", guidance: .init(status: .uncertain, summary: question)),
      textUnit(question),
    ]]
    model.setGuidanceModeArmed(true)
    model.input = "Show me my account on this screen"
    model.send()
    try await until { !model.busy }
    #expect(probe.frames.count == 1)
    #expect(model.guidanceSession.workflow?.phase == .needsAttention)
    #expect(model.messages.last?.text == question)
    #expect(model.guidanceRuntime.isActive)
  }

  @Test func shortFollowupKeepsOriginalGoalWorkflowAndFreshImageWithoutCapabilityDenial()
    async throws
  {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    let goal = "Help me open the profile panel"
    model.setGuidanceModeArmed(true)
    model.input = goal
    model.send()
    try await until { probe.inputs.count == 1 && !model.busy }
    let runtimeID = model.guidanceRuntime.id
    let workflowID = model.guidanceSession.workflow?.id
    let oldFrame = try #require(probe.frames.first)
    model.messages.append(.init(role: "assistant", text: "This session has no screen access."))
    model.messages.append(.init(role: "assistant", text: "Find the public account icon."))
    model.input = "What's next?"
    model.send()
    #expect(model.activeGuidanceRequest?.prompt == goal)
    try await until { probe.inputs.count == 2 && !model.busy }

    let input = probe.inputs[1]
    let fresh = probe.frames[1]
    #expect(model.guidanceRuntime.id == runtimeID && model.guidanceRuntime.goal == goal)
    #expect(model.guidanceSession.workflow?.id == workflowID)
    #expect(model.guidanceSession.workflow?.checks.count == 2)
    #expect(fresh.frameID != oldFrame.frameID && input.image == fresh.image)
    #expect(
      input.context.contains(fresh.semanticText) && !input.context.contains(oldFrame.semanticText))
    #expect(input.messages.last?.text.contains(goal) == true)
    #expect(input.messages.last?.text.contains("What's next?") == true)
    #expect(input.messages.first?.text == "Find the public account icon.")
    #expect(!input.messages.contains { $0.text.contains("no screen access") })
    #expect(input.scene == nil && model.error == nil)
  }

  @Test func scrollAndVisualChangesCoalesceOneFreshCheckAndRejectOldUnit() async throws {
    let probe = ActiveGuidanceProbe()
    probe.blockedCalls = [0]
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { probe.inputs.count == 1 && probe.gates[0]?.entered == true }
    let oldScope = try #require(model.activeGuidanceObservationScope)
    let runtimeID = try #require(model.guidanceRuntime.id)
    model.receiveGuidanceObservation(
      scope: oldScope, event: event(.scroll, sequence: 1))
    model.receiveGuidanceObservation(
      scope: oldScope, event: event(.visualChange, sequence: 2))
    #expect(model.guidanceRuntime.id == runtimeID && model.guidanceRuntime.isDirty)
    #expect(model.guidanceRuntime.sceneEpoch == 2)
    // Invoke the old host callback from this noncancelled test task, so it must
    // fail on generation/evidence ownership rather than only task cancellation.
    do {
      try await probe.handlers[0](textUnit("OBSOLETE_PUBLIC_INSTRUCTION"))
      Issue.record("An old generation's provider unit must not be admitted")
    } catch { #expect(error is CancellationError) }
    probe.gates[0]?.release()
    try await until { probe.inputs.count == 2 && !model.busy && probe.finishedCalls == 2 }
    try await Task.sleep(for: .milliseconds(350))

    #expect(probe.inputs.count == 2 && probe.frames.count == 2)
    #expect(model.guidanceRuntime.id == runtimeID && !model.guidanceRuntime.isDirty)
    #expect(probe.frames[0].frameID != probe.frames[1].frameID)
    #expect(!model.messages.contains { $0.text == "OBSOLETE_PUBLIC_INSTRUCTION" })
    #expect(model.guidanceSession.workflow?.checks.count == 2 && model.error == nil)
  }

  @Test(arguments: ["stop", "suspend", "off"])
  func revocationRejectsQueuedObservationAndProviderCallbacks(_ reason: String) async throws {
    let probe = ActiveGuidanceProbe()
    probe.blockedCalls = [0]
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { probe.inputs.count == 1 && probe.gates[0]?.entered == true }
    let scope = try #require(model.activeGuidanceObservationScope)
    let previousGeneration = model.taskGeneration
    switch reason {
    case "suspend": model.suspendGuidance()
    case "off": model.setGuidanceModeArmed(false)
    default: model.stop()
    }
    let generation = model.taskGeneration
    #expect(generation > previousGeneration && !model.guidanceRuntime.isActive)
    #expect(model.activeGuidanceObservationScope == nil && model.activeGuidanceRequest == nil)
    model.receiveGuidanceObservation(scope: scope, event: event(.visualChange, sequence: 99))
    do {
      try await probe.handlers[0](textUnit("REVOKED_PUBLIC_INSTRUCTION"))
      Issue.record("A revoked callback must not be admitted")
    } catch { #expect(error is CancellationError) }
    probe.releaseAll()
    try await until { probe.finishedCalls == 1 }
    try await Task.sleep(for: .milliseconds(350))
    #expect(model.taskGeneration == generation && !model.guidanceRuntime.isActive)
    #expect(probe.frames.count == 1 && probe.inputs.count == 1 && !model.busy)
    #expect(!model.messages.contains { $0.text == "REVOKED_PUBLIC_INSTRUCTION" })
    #expect(reason == "stop" || !model.guidanceModeArmed)
  }

  @Test func repeatedVisualOnlyChangesKeepOneInferenceAndDeferItsUnseenAssessments()
    async throws
  {
    let probe = ActiveGuidanceProbe()
    probe.blockedCalls = [0]
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { probe.inputs.count == 1 && probe.gates[0]?.entered == true }
    let scope = try #require(model.activeGuidanceObservationScope)
    let generation = model.taskGeneration
    let runtimeID = model.guidanceRuntime.id
    let workflow = model.guidanceSession.workflow
    let request = model.activeGuidanceRequest
    for sequence in 1...40 {
      model.receiveGuidanceObservation(
        scope: scope, event: event(.visualChange, sequence: UInt64(sequence)))
    }
    try await Task.sleep(for: .milliseconds(350))
    #expect(model.taskGeneration == generation && model.busy)
    #expect(model.guidanceRuntime.id == runtimeID && model.guidanceRuntime.isDirty)
    #expect(!model.guidanceRuntime.hasHardChange && model.guidanceRuntime.sceneEpoch == 40)
    #expect(probe.frames.count == 1 && probe.inputs.count == 1)
    #expect(model.activeGuidanceRequest == request)
    #expect(model.guidanceSession.workflow == workflow)
    #expect(model.guidanceSession.workflow?.checks.count == 1)

    // The provider has not seen these changed pixels. Text/completion claims
    // must be deferred even though its one inference is still allowed to run.
    try await probe.handlers[0](textUnit("UNSEEN_VISUAL_STATE"))
    try await probe.handlers[0](
      ProviderUnit(
        type: "guidanceStatus", text: nil, title: nil, nodes: nil, removeIDs: nil, target: nil,
        guidance: .init(status: .complete, summary: "Unseen state claimed complete.")))
    #expect(model.guidanceSession.workflow == workflow)
    #expect(!model.messages.contains { $0.text == "UNSEEN_VISUAL_STATE" })
    #expect(
      model.diagnosticEvents.filter {
        $0["event"] == "guidance.live.visualPending.unitDeferred"
      }.count == 2)

    // Stop before the blocked provider returns; no real or injected refresh is
    // needed to prove that its queued late callback cannot restart a check.
    model.stop()
    let stoppedGeneration = model.taskGeneration
    probe.releaseAll()
    try await until { probe.finishedCalls == 1 }
    #expect(stoppedGeneration > generation && model.taskGeneration == stoppedGeneration)
    #expect(!model.guidanceRuntime.isActive && model.activeGuidanceObservationScope == nil)
    #expect(probe.frames.count == 1 && probe.inputs.count == 1 && !model.busy)
    #expect(model.guidanceSession.workflow?.phase == .paused)
    #expect(model.guidanceSession.workflow?.checks.count == 1)
  }

  @Test func terminalForegroundRoundTripRearmsEvenWhenSourceMetadataReturnsToA() async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { probe.inputs.count == 1 && !model.busy }
    let old = try #require(model.activeGuidanceObservationScope)
    let runtimeID = model.guidanceRuntime.id
    // This terminal metadata represents A→B. Returning the authored foreground
    // reader to A before settlement reproduces the host's same-metadata edge.
    probe.foregroundPID = 555_555
    model.receiveGuidanceObservation(scope: old, event: event(.foregroundChanged, sequence: 1))
    #expect(model.activeGuidanceObservationScope == nil)
    probe.foregroundPID = 424_242
    try await until { probe.inputs.count == 2 && !model.busy }
    let replacement = try #require(model.activeGuidanceObservationScope)
    #expect(replacement.leaseID != old.leaseID)
    #expect(
      replacement.foregroundPID == old.foregroundPID && replacement.sourceRect == old.sourceRect)
    #expect(model.guidanceRuntime.id == runtimeID && !model.guidanceRuntime.isDirty)
    let epoch = model.guidanceRuntime.sceneEpoch
    model.receiveGuidanceObservation(scope: old, event: event(.scroll, sequence: 100))
    #expect(model.guidanceRuntime.sceneEpoch == epoch && !model.guidanceRuntime.isDirty)
    #expect(probe.frames.count == 2 && model.error == nil)
  }

  @Test(arguments: [false, true])
  func short3DFollowupUsesUserTopicAndRequiresAHostAdmitted3DScene(_ emitMesh: Bool) async throws {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer {
      model.stop()
      probe.releaseAll()
    }
    model.setGuidanceModeArmed(true)
    model.input = "Help me open the profile panel"
    model.send()
    try await until { probe.inputs.count == 1 && !model.busy }
    let scope = try #require(model.activeGuidanceObservationScope)
    model.messages = [
      .init(role: "user", text: "Explain how a rocket works"),
      .init(role: "assistant", text: "This session is text-only and has no 3D viewer."),
    ]
    probe.emitMesh = emitMesh
    model.onSceneReady = { [weak model] in
      guard let model, let presentation = model.explanationPresentation else { return }
      // A host submission acknowledgement only; no native renderer is mounted.
      model.acknowledgeExplanationRenderSubmitted(presentation)
    }
    model.input = "Show it in 3D"
    model.send()
    try await until { probe.inputs.count == 2 && !model.busy }
    let input = probe.inputs[1]
    #expect(
      input.responsePolicy.route == .notebook && !input.responsePolicy.includesExistingNotebook)
    #expect(input.messages.map(\.text) == ["Explain how a rocket works", "Show it in 3D"])
    #expect(input.scene == nil && input.image == nil)
    #expect(!model.guidanceRuntime.isActive && model.activeGuidanceObservationScope == nil)
    let generation = model.taskGeneration
    model.receiveGuidanceObservation(scope: scope, event: event(.visualChange, sequence: 99))
    #expect(model.taskGeneration == generation && !model.guidanceRuntime.isActive)
    if emitMesh {
      #expect(model.error == nil)
      #expect(
        model.scene?.nodes.contains { $0.kind == .mesh && $0.spatial3D?.geometry != nil } == true)
      #expect(model.diagnosticEvents.contains { $0["event"] == "visual.accepted" })
    } else {
      #expect(model.error?.contains("without the requested 3D scene") == true)
      #expect(!model.diagnosticEvents.contains { $0["event"] == "visual.accepted" })
    }
    #expect(probe.frames.count == 1 && probe.nativeSpeechCalls == 0)
  }

  @Test(arguments: ["diagram", "wrong dimension", "text", "removed drawing"])
  func followup2DRequiresTheRequestedDrawingInThisTurnsFinalRevision(_ response: String)
    async throws
  {
    let probe = ActiveGuidanceProbe()
    let fixture = try makeFixture(probe)
    let model = fixture.model
    defer { model.stop() }
    model.setGuidanceModeArmed(true)
    model.scene = try SceneDocument(title: "Earlier diagram", nodes: [
      SceneNode(id: "old", kind: .ellipse, width: 20, height: 40),
    ]).validated()
    let previousScene = model.scene
    model.messages = [
      .init(role: "user", text: "Explain the phases of the Moon."),
      .init(role: "assistant", text: "This session has no diagram viewer."),
    ]
    let diagram = #"{"type":"scene","nodes":[{"id":"orbit","kind":"ellipse","x":90,"y":40,"width":140,"height":60}]}"#
    let remove = #"{"type":"scene","removeIDs":["orbit"]}"#
    switch response {
    case "diagram": probe.sceneUnits = [diagram]
    case "wrong dimension": probe.emitMesh = true
    case "removed drawing": probe.sceneUnits = [diagram, remove]
    default: break
    }
    model.input = "In 2D please"
    model.send()
    try await until { probe.inputs.count == 1 && !model.busy }
    let input = probe.inputs[0]
    #expect(input.responsePolicy.requiredVisual == .diagram2D)
    #expect(input.messages.map(\.text) == ["Explain the phases of the Moon.", "In 2D please"])
    #expect(input.scene == nil && input.image == nil && probe.frames.isEmpty)
    if response == "diagram" {
      #expect(model.error == nil && model.scene?.nodes.map(\.id) == ["orbit"])
    } else {
      #expect(model.error?.contains("2D drawing") == true)
      if response == "text" || response == "wrong dimension" { #expect(model.scene == previousScene) }
    }
  }

  private func makeFixture(_ probe: ActiveGuidanceProbe) throws -> ActiveGuidanceFixture {
    let bytes = try jpeg()
    let voice = VoiceService(nativeSpeak: { _ in probe.nativeSpeechCalls += 1 }, nativeStop: {})
    let model = AppModel(
      acceptanceMode: true, voice: voice, observeGuidanceSceneChanges: false,
      guidanceForegroundPID: { probe.foregroundPID }, presentGuidancePanel: { _ in },
      screenGuidanceEnabled: { true },
      automaticGuidanceCapture: { request, _, _, _ in
        let frameID = UUID()
        let candidate = ScreenGroundingCandidate(
          id: ScreenGrounding.candidateID(frameID: frameID, index: 0), source: .ocr,
          role: "text", label: "Public control", enabled: true, actionable: false,
          x: 0.1, y: 0.1, width: 0.2, height: 0.1)
        var candidates = [candidate]
        if probe.includeNativeControl {
          candidates.append(ScreenGroundingCandidate(
            id: ScreenGrounding.candidateID(frameID: frameID, index: 1), source: .accessibility,
            role: "AXButton", label: candidate.label, enabled: true, actionable: true,
            x: candidate.x, y: candidate.y, width: candidate.width, height: candidate.height))
        }
        let frame = OpenCompanion.ScreenEvidence(
          frameID: frameID, revision: UInt64(probe.frames.count + 1),
          capturedAt: ProcessInfo.processInfo.systemUptime, displayID: probe.displayID,
          foregroundPID: probe.foregroundPID, foregroundName: "Authored public application",
          screenRect: .init(x: -800, y: -200, width: 800, height: 600),
          image: probe.replacementImage ?? bytes,
          semanticText: "PUBLIC_FRAME_\(probe.frames.count + 1) " + candidate.id,
          groundingCandidates: candidates, imageWidth: 32, imageHeight: 24)
        probe.requests.append(request)
        probe.frames.append(frame)
        return frame
      },
      responseStream: { input, onUnit, onText in
        let index = probe.inputs.count
        probe.inputs.append(input)
        probe.handlers.append(onUnit)
        defer { probe.finishedCalls += 1 }
        if let geometry = probe.geometry {
          try await onText(.init(unitID: 0, text: "", isComplete: false, guidanceGeometry: geometry))
        }
        if probe.blockedCalls.contains(index) {
          let gate = ActiveGuidanceGate()
          probe.gates[index] = gate
          await gate.wait()
        }
        if input.responsePolicy.route == .screenGuidance, probe.replies.indices.contains(index) {
          for unit in probe.replies[index] { try await onUnit(unit) }
        } else if input.responsePolicy.route == .screenGuidance {
          try await onUnit(
            ProviderUnit(
              type: "guidanceStatus", text: nil, title: nil, nodes: nil, removeIDs: nil,
              target: nil,
              guidance: .init(status: .uncertain, summary: "Public fresh frame inspected.")))
        } else if input.responsePolicy.allowsNotebook, !probe.sceneUnits.isEmpty {
          for json in probe.sceneUnits {
            try await onUnit(JSONDecoder().decode(ProviderUnit.self, from: Data(json.utf8)))
          }
        } else if input.responsePolicy.allowsNotebook, probe.emitMesh {
          let scene = try JSONDecoder().decode(
            ProviderUnit.self,
            from: Data(
              ##"{"type":"scene","title":"Public 3D part","nodes":[{"id":"part","kind":"mesh","fill":"#4488CC","spatial3D":{"geometry":{"type":"sphere","radius":1,"segments":12}}}]}"##
                .utf8))
          try await onUnit(scene)
        } else {
          try await onUnit(textUnit("Public text answer without geometry."))
        }
      })
    // The authored responder is the only provider path. In particular, PTT
    // must not prewarm a real managed Codex process during these tests.
    model.providerMode = "OpenAI-compatible"
    model.configuration.speechEnabled = false
    return .init(model: model, voice: voice)
  }

  private func submit(
    _ text: String, authoredPTT: Bool, fixture: ActiveGuidanceFixture, probe: ActiveGuidanceProbe
  ) throws {
    if !authoredPTT {
      fixture.model.input = text
      fixture.model.send()
      return
    }
    let forward = fixture.voice.onInputState
    fixture.voice.onInputState = { snapshot in
      if snapshot.mode == .pushToTalk { probe.voiceID = snapshot.sessionID }
      forward?(snapshot)
    }
    defer { fixture.voice.onInputState = forward }
    fixture.model.beginPushToTalk()
    let id = try #require(probe.voiceID)
    let completion = try #require(fixture.voice.onInputCompletion)
    // Synchronous completion cancels the queued recognizer startup before any
    // suspension; this is callback routing, not actual hotkey/microphone proof.
    completion(.init(sessionID: id, mode: .pushToTalk, transcript: text, isFinal: true))
  }

  private func event(_ reason: GuidanceObservationEvent.Reason, sequence: UInt64)
    -> GuidanceObservationEvent
  {
    .init(reason: reason, timestamp: ProcessInfo.processInfo.systemUptime, sequence: sequence)
  }

  private func textUnit(_ text: String) -> ProviderUnit {
    .init(type: "text", text: text, title: nil, nodes: nil, removeIDs: nil, target: nil)
  }

  private func jpeg(red: CGFloat = 0.2) throws -> Data {
    let context = try #require(
      CGContext(
        data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 128,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.7, alpha: 1))
    context.fill(.init(x: 0, y: 0, width: 32, height: 24))
    let image = try #require(context.makeImage())
    let bytes = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return bytes as Data
  }

  private func until(_ ready: @MainActor () -> Bool) async throws {
    for _ in 0..<500 {
      if ready() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Authored active-guidance checkpoint did not settle")
    throw ActiveGuidanceTestFailure.checkpoint
  }
}

@MainActor private struct ActiveGuidanceFixture {
  let model: AppModel
  let voice: VoiceService
}

@MainActor private final class ActiveGuidanceProbe {
  var replies: [[ProviderUnit]] = []
  var displayID: CGDirectDisplayID = 7
  var foregroundPID: pid_t = 424_242
  var frames: [OpenCompanion.ScreenEvidence] = []
  var requests: [ScreenGuidanceRequest] = []
  var inputs: [ReasoningTurnInput] = []
  var handlers: [@Sendable (ProviderUnit) async throws -> Void] = []
  var replacementImage: Data?
  var includeNativeControl = false
  var geometry: ProviderTarget?
  var blockedCalls: Set<Int> = []
  var gates: [Int: ActiveGuidanceGate] = [:]
  var finishedCalls = 0
  var nativeSpeechCalls = 0
  var voiceID: UUID?
  var sceneUnits: [String] = []
  var emitMesh = false
  func releaseAll() { for gate in gates.values { gate.release() } }
}

@MainActor private final class ActiveGuidanceGate {
  private var continuation: CheckedContinuation<Void, Never>?
  private(set) var entered = false
  func wait() async {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      entered = true
    }
  }
  func release() {
    continuation?.resume()
    continuation = nil
  }
}

private enum ActiveGuidanceTestFailure: Error { case checkpoint }
