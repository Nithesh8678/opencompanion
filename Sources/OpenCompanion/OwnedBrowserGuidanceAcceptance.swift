import AppKit
import CryptoKit
@preconcurrency import WebKit

/// An opt-in, disposable public browser with real screenshot inference and
/// native marks. Its DOM is available to the independent action oracle only.
@MainActor enum OwnedBrowserGuidanceAcceptance {
  private static let fixtureDigest =
    "e0e50ddcb3a5fa9a55bc100d3640bab061c6715971d398d0f90923b28ceef965"
  private static let tableDigest =
    "61ab848b8d710ae63c1929caaa1d3a551a328455443cd51b1398f00d98b59f69"
  // A virtual foreground lease for the fixture, never passed to AX, CGEvent or ScreenCaptureKit.
  fileprivate static let scopeID = pid_t.max
  private struct Admission {
    let target: ProviderTarget
    let frame: ScreenEvidence
    let generation: UInt64
    let flight: Flight?
    let mounted = ProcessInfo.processInfo.systemUptime
    let landing: Task<Landing, Error>
    var armed: ActionLease? = nil
  }

  private struct ActionLease {
    let id: UUID
    let time: TimeInterval
  }

  private struct Landing: Sendable {
    let tip: CGPoint
    let reachedEdge: TimeInterval
    let firstContact: TimeInterval
  }

  private struct Flight {
    let began: TimeInterval
    let approach: TimeInterval
  }

  /// Use one monotonic clock throughout. The native admission callback follows
  /// panel mounting but can precede the animated stroke. Report those separately.
  private static func markTiming(
    _ admission: Admission, landing: Landing?, triggeredAt: TimeInterval, capture: TimeInterval?,
    events: [[String: String]]
  ) -> [String: Double] {
    let mounted = admission.mounted
    var ms = [
      "triggerToMount": (mounted - triggeredAt) * 1_000,
    ]
    if let landing {
      ms["triggerToCursorEdge"] = (landing.reachedEdge - triggeredAt) * 1_000
      ms["triggerToObservedLanding"] = (landing.firstContact - triggeredAt) * 1_000
    }
    if let armed = admission.armed {
      ms["triggerToArmed"] = (armed.time - triggeredAt) * 1_000
    }
    if let flight = admission.flight {
      ms["triggerToFlight"] = (flight.began - triggeredAt) * 1_000
      ms["plannedApproach"] = flight.approach * 1_000
      ms["triggerToEstimatedInk"] =
        (max(mounted, flight.began + flight.approach) - triggeredAt) * 1_000
    }
    // A provisional preview can belong to the outgoing generation during
    // the transition. Attribute it by the action interval, never as confirmation.
    if let preview = events.first(where: { item in
      guard item["event"] == "guidance.preview.visible",
        let time = item["time"].flatMap(Double.init)
      else { return false }
      return time >= triggeredAt && time <= mounted
    }), let time = preview["time"].flatMap(Double.init) {
      ms["triggerToProvisionalPreview"] = (time - triggeredAt) * 1_000
    }
    guard let capture else { return ms }
    ms["triggerToCapture"] = (capture - triggeredAt) * 1_000
    let clock = eventClock(events, generation: admission.generation)
    if let moved = clock["fixture.preview.cursorMoved"], moved >= triggeredAt, moved <= mounted {
      ms["triggerToObservedPreviewMotion"] = (moved - triggeredAt) * 1_000
    }
    if let captured = clock["guidance.capture.accepted"] {
      ms["captureToAccepted"] = (captured - capture) * 1_000
    }
    if let request = clock["guidance.provider.requestStarted"], request <= mounted {
      ms["requestToMount"] = (mounted - request) * 1_000
      if let stage = clock["guidance.stage.provider"] {
        ms["providerStageToRequest"] = (request - stage) * 1_000
      }
    }
    if let sent = clock["guidance.provider.turnSubmitted"], sent <= mounted {
      ms["submissionToMount"] = (mounted - sent) * 1_000
      if let first = clock["guidance.provider.firstTextDelta"], first <= mounted {
        ms["submissionToFirstDelta"] = (first - sent) * 1_000
        ms["firstDeltaToMount"] = (mounted - first) * 1_000
      }
    }
    return ms
  }

  private static func eventClock(
    _ events: [[String: String]], generation: UInt64
  ) -> [String: TimeInterval] {
    var result: [String: TimeInterval] = [:]
    for item in events where item["generation"] == String(generation) {
      guard let name = item["event"], result[name] == nil,
        let value = item["time"].flatMap(Double.init)
      else { continue }
      result[name] = value
    }
    return result
  }

  static func run(output: URL, fixture: URL, executable: String) async throws {
    let fm = FileManager.default
    guard output.isFileURL, fixture.isFileURL else { throw failure("Local paths required") }
    try fm.createDirectory(
      at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try fm.contentsOfDirectory(atPath: output.path).isEmpty else {
      throw failure("Use an empty output directory")
    }
    let began = ProcessInfo.processInfo.systemUptime
    var steps: [[String: Any]] = []
    var receipt: [String: Any] = [
      "sourceRevision": Bundle.main.object(forInfoDictionaryKey: "OpenCompanionSourceRevision")
        as? String ?? "development",
      "capture": "WKWebView.takeSnapshot of the pinned, app-owned public form only",
      "input": "DOM hit-test and activation plus injected coordinator down/up or manual Continue",
      "observation":
        "Virtual foreground lease; no OS event monitors, global input, AX, microphone or desktop capture",
      "timingBasis":
        "Monotonic milliseconds from Send, the previous injected Continue/click, or the previous tour caption finish. Mount follows native panel submission. Armed requires a live coordinator lease after acceptance. Estimated ink includes the planned cursor approach. Display scanout is unmeasured.",
      "provider":
        "Authenticated Codex app-server; real image inputs with no DOM or ground-truth coordinates supplied",
    ]
    func write(_ passed: Bool, _ result: String) throws {
      receipt["passed"] = passed
      receipt["result"] = result
      receipt["steps"] = steps
      receipt["elapsedMS"] = (ProcessInfo.processInfo.systemUptime - began) * 1_000
      try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys, .prettyPrinted])
        .write(to: output.appendingPathComponent("owned-browser-guidance.json"), options: .atomic)
    }
    do {
      let table = ProcessInfo.processInfo.environment["OPENCOMPANION_OWNED_TABLE"] == "1"
      let sourceURL = table
        ? fixture.deletingLastPathComponent().appendingPathComponent("GuidanceTableDashboard.html")
        : fixture
      let properties = try sourceURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard properties.isRegularFile == true, let size = properties.fileSize,
        (1...16_384).contains(size)
      else {
        throw failure("Expected the pinned public guidance fixture")
      }
      let handle = try FileHandle(forReadingFrom: sourceURL)
      defer { try? handle.close() }
      guard let source = try handle.read(upToCount: 16_385), source.count == size,
        digest(source) == (table ? tableDigest : fixtureDigest), let html = String(data: source, encoding: .utf8)
      else {
        throw failure("The input does not match the pinned public HTML fixture")
      }
      let page = try PublicPage(output: output, table: table)
      defer { page.window.close() }
      try await page.load(html)
      let fixturePID = scopeID
      let model = AppModel(
        acceptanceMode: true, observeGuidanceSceneChanges: false,
        guidanceForegroundPID: { fixturePID },
        presentGuidancePanel: { $0.order(.above, relativeTo: page.window.windowNumber) },
        screenGuidanceEnabled: { true }, scopedGuidanceRefresh: { _ in try await page.capture() },
        automaticGuidanceCapture: { _, generation, _, _ in
          try await page.capture(generation: generation)
        })
      let visualOnly = table && ProcessInfo.processInfo.environment["OPENCOMPANION_TABLE_PIXELS"] == "1"
      let releaseWait: (@MainActor () async throws -> Void)?
      if visualOnly {
        releaseWait = { try await Task.sleep(for: .milliseconds(350)) }
      } else {
        releaseWait = nil
      }
      let coordinator = ScreenGuidanceCoordinator(
        model: model, observeInput: false, foregroundPID: { fixturePID },
        authoredReleaseWait: releaseWait)
      let changes = TableChanges(visualOnly: visualOnly)
      if table {
        model.hasGuidanceInteractionHandoff = { [weak coordinator] in
          coordinator?.hasInteractionHandoff == true
        }
      }
      let cursor = CursorCompanionCoordinator(
        model: model, observePointer: false, preferences: .init(),
        guidanceForegroundPID: { fixturePID })
      cursor.pointerMoved(to: CGPoint(x: page.window.frame.midX, y: page.window.frame.midY))
      model.onCursorResponseStarted = { cursor.beginResponse(generation: $0, isGuidance: $1) }
      model.onCursorCancelled = {
        cursor.cancel(generation: $0)
        if table { coordinator.cancel() }
      }
      model.onGuidanceVisualsRevoked = { cursor.cancel(generation: $0) }
      model.onGuidanceVisibilitySuspended = { cursor.setGuidanceVisibilitySuspended($0) }
      // A visible provisional panel alone does not prove that the cursor moved.
      // Chain the real preview callback, then sample the submitted native glyph.
      let showPreview = model.onGuidancePreview
      var previewSampler: Task<Void, Never>?
      defer {
        previewSampler?.cancel()
        model.onGuidancePreview = showPreview
      }
      model.onGuidancePreview = { [weak model] generation, bounds in
        previewSampler?.cancel()
        let before = cursor.snapshot
        let initial = before.visible ? submittedTip() : nil
        showPreview?(generation, bounds)
        guard bounds != nil else { return }
        previewSampler = Task { @MainActor [weak model] in
          var origin = initial
          let deadline = ContinuousClock.now + .seconds(5)
          while !Task.isCancelled, ContinuousClock.now < deadline,
            model?.taskGeneration == generation
          {
            let current = cursor.snapshot
            if current.generation == generation, current.visible, !current.following,
              let tip = submittedTip()
            {
              if let origin, hypot(tip.x - origin.x, tip.y - origin.y) >= 1 {
                model?.record("fixture.preview.cursorMoved")
                return
              }
              if origin == nil { origin = tip }
            }
            do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
          }
        }
      }
      var flight: Flight?
      model.onCursorTargetPlanned = { generation, target, evidence, layout in
        previewSampler?.cancel()
        let start = ProcessInfo.processInfo.systemUptime
        let delay = cursor.guide(
          target: target, evidence: evidence, generation: generation, annotationLayout: layout)
        flight = Flight(began: start, approach: delay)
        return delay
      }
      model.onGuidanceCaptionStarted = {
        cursor.beginGuidanceNarration(text: $0, context: $1, nativeSpeech: $2)
      }
      var completedCaptions: [String] = []
      var captionEnds: [TimeInterval] = []
      var spoken = Set<UUID>()
      var firstSpeechRange: [UInt64: TimeInterval] = [:]
      model.onNarrationCaptionUpdate = { update in
        if update.kind == .range {
          spoken.insert(update.context.narrationID)
          if firstSpeechRange[update.context.generation] == nil {
            firstSpeechRange[update.context.generation] = update.observedUptime
          }
        }
        cursor.updateNarration(update)
      }
      model.onNarrationCaptionFinished = { context in
        cursor.finishNarration(context: context)
        if spoken.contains(context.narrationID) {
          completedCaptions.append(cursor.snapshot.text)
          captionEnds.append(ProcessInfo.processInfo.systemUptime)
        }
      }
      cursor.onNarrationCaptionCompleted = { [weak model, weak cursor] in
        completedCaptions.append(cursor?.snapshot.text ?? "")
        captionEnds.append(ProcessInfo.processInfo.systemUptime)
        model?.completeExplanationCaption(context: $0)
      }
      defer {
        cursor.shutdown()
        receipt["trace"] = Array(model.diagnosticEvents.suffix(160))
        receipt["scopedCaptureCount"] = page.captureCount
        coordinator.shutdown()
        model.stop()
      }
      let tour = ProcessInfo.processInfo.environment["OPENCOMPANION_OWNED_TOUR"] == "1"
      let requireLocal = !tour && ProcessInfo.processInfo.environment["OPENCOMPANION_REQUIRE_LOCAL"] == "1"
      receipt["requireLocalUnderOneSecond"] = requireLocal
      var quickLocalSteps = 0
      var firstContour: [UInt64: TimeInterval] = [:]
      var visits: [Admission] = []
      var pending: Admission?
      var samplers: [Task<Landing, Error>] = []
      defer { samplers.forEach { $0.cancel() } }
      model.onScreenGuidanceTargetAccepted = { target, frame, generation, request in
        // Observe the landing immediately, even if the provider is still streaming.
        // A dashboard user can act while the model is still streaming.
        let sampler = Task { @MainActor in
          guard let global = ScreenGuidancePolicy.targetRect(target, in: frame.screenRect)
          else { throw failure("The guidance target has no screen bounds") }
          return try await verifyPointing(cursor, at: global) {
            if !tour, firstContour[generation] == nil,
              model.overlay.hasPresentedContour(frameID: frame.frameID, owner: generation)
            {
              firstContour[generation] = ProcessInfo.processInfo.systemUptime
            }
          }
        }
        samplers.append(sampler)
        var admission = Admission(
          target: target, frame: frame, generation: generation, flight: flight, landing: sampler)
        flight = nil
        if tour { visits.append(admission) }
        coordinator.accept(
          target: target, evidence: frame, generation: generation, request: request)
        if target.advanceOn == "click" || (target.advanceOn == "manual" && target.awaitUser == true)
        {
          let id = target.advanceOn == "click"
            ? coordinator.clickObservationLeaseID : coordinator.manualStep?.id
          if let id {
            admission.armed = ActionLease(id: id, time: ProcessInfo.processInfo.systemUptime)
          }
          pending = admission
        }
      }
      model.providerMode = "ChatGPT via Codex"
      model.codexPath = executable
      // Only this in-memory acceptance model changes. Never call saveSettings().
      let requestedModel = ProcessInfo.processInfo.environment["OPENCOMPANION_OWNED_MODEL"]
      if let requestedModel {
        guard ["gpt-6-luna", "gpt-5.6-luna", "gpt-6.2-sol"].contains(requestedModel) else {
          throw failure("Unsupported fixture model override")
        }
        model.codexModel = requestedModel
        model.guidanceModelPreference = .conversation
      } else {
        model.guidanceModelPreference = .terra
      }
      let routingEvent = requestedModel == nil
        ? "guidance.model.terraGuidance" : "guidance.model.configuredGuidance"
      receipt["requestedModel"] = requestedModel ?? "terra"
      let wrongValue = ProcessInfo.processInfo.environment["OPENCOMPANION_OWNED_WRONG_VALUE"] == "1"
      let env = ProcessInfo.processInfo.environment
      let voiceTest = env["OPENCOMPANION_EARLY_VOICE_TEST"] == "1"
      let requireEarly = env["OPENCOMPANION_REQUIRE_EARLY"] == "1"
      guard (!voiceTest || !tour), (!requireEarly || (voiceTest && !wrongValue)) else {
        throw failure("Early timing requires the authored push-to-talk form workflow")
      }
      // Push-to-talk requests real narration even when typed speech is disabled.
      let speech = voiceTest || env["OPENCOMPANION_OWNED_SPEECH"] == "1"
      let immediate = env["OPENCOMPANION_TABLE_IMMEDIATE"] == "1"
      let silent = env["OPENCOMPANION_TABLE_SILENT"] == "1"
      let delayed = silent || env["OPENCOMPANION_TABLE_DELAYED"] == "1"
      let unnamed = env["OPENCOMPANION_TABLE_UNNAMED"] == "1"
      let missed = env["OPENCOMPANION_TABLE_MISSED_CLICK"] == "1"
      guard (!(immediate || delayed || unnamed || missed) || table),
        !unnamed || (voiceTest && !wrongValue), !(missed && delayed)
      else {
        throw failure("Dashboard options require the table fixture. Unnamed entry requires voice and no wrong value.")
      }
      receipt["speechRequested"] = speech
      model.configuration.speechEnabled = speech
      model.setGuidanceModeArmed(true)
      let warm = ProcessInfo.processInfo.environment["OPENCOMPANION_OWNED_WARM"] == "1"
      receipt["prewarmRequested"] = warm
      if warm {
        let start = ProcessInfo.processInfo.systemUptime
        model.prepareLiveGuidanceProvider()
        while true {
          let now = ProcessInfo.processInfo.systemUptime
          receipt["preparationMS"] = (now - start) * 1_000
          let events = model.diagnosticEvents
          if let prepared = events.last(where: { $0["event"] == "guidance.provider.prepared" }),
            let time = prepared["time"].flatMap(Double.init), time >= start, time - start <= 6
          {
            receipt["preparationMS"] = (time - start) * 1_000
            break
          }
          guard now - start < 6,
            !events.contains(where: { $0["event"] == "guidance.provider.preparationUnavailable" })
          else { throw failure("Provider preparation did not complete within six seconds") }
          try await Task.sleep(for: .milliseconds(10))
        }
      }
      model.input =
        "Help me name this public project Release QA, turn off Protect data, and save it. Guide me one step at a time and check the page afterward."
      if tour {
        receipt["input"] = "Read-only tour. DOM checks only, no actions."
        model.input = """
          Give me a visual tour of this screen. Point to and explain each of these three controls
          in order: Project name input, Protect data checkbox, Save project button.
          I only want to learn what they mean. Do not ask me to click or type anything.
          """
      }
      if table {
        guard !tour else {
          throw failure("Run dashboard navigation separately from the project form checks")
        }
        receipt["input"] = "DOM hit-tested clicks and incremental text input with authored layout, typing and visual signals. No explicit Continue."
        receipt["scenario"] = "tableDashboard"
        receipt["actOnContour"] = immediate
        receipt["editorDelayMS"] = delayed ? 420 : 0
        receipt["editorSignalOmitted"] = silent
        receipt["stopAtBlankField"] = unnamed
        receipt["editorClickOmitted"] = missed
        receipt["verifyCursorLanding"] = !immediate
        receipt["timingBasis"] =
          "Monotonic milliseconds from Send, mouse-down before the DOM click, or immediately before the final edit. Confirmation requires both a live action lease and a complete contour sampled in native presentation. Cursor landing is timed separately unless interrupted intentionally. Physical input and display scanout are unmeasured."
        model.input = "Guide me through creating a table named Travel expenses in this workspace. Show one step at a time and check that it was saved."
      }
      let sentAt: TimeInterval
      if voiceTest {
        receipt["timingBasis"] =
          "First trigger is the authored key release. Includes recognition tail, fresh capture and confirmation. The later of the live lease and sampled complete native contour counts. Physical keyboard, microphone, ASR and display scanout are unmeasured."
        receipt["input"] =
          "Authored cumulative recognizer callbacks, then DOM hit-tested interactions on the pinned page"
        let result = try await submitAuthoredVoice(
          model: model, page: page, unnamed: unnamed, exact: env["OPENCOMPANION_EARLY_EXACT_TEST"] == "1",
          hasAdmission: { !samplers.isEmpty })
        sentAt = result.release
        receipt["authoredVoice"] = result.timing
        receipt["holdModelRequestSentBeforeRelease"] = model.diagnosticEvents.contains {
          $0["event"] == "guidance.early.transportSent"
            && ($0["time"].flatMap(Double.init) ?? .infinity) < sentAt
        }
      } else {
        sentAt = ProcessInfo.processInfo.systemUptime
        model.send()
      }
      var triggeredAt = sentAt
      guard let workflowID = model.guidanceSession.workflow?.id, model.guidanceRuntime.isActive
      else { throw failure("Active guidance did not start") }
      let controls = table ? ["tables", "create", "name", "save"] : ["name", "protect", "save"]
      var previousGeneration: UInt64?
      var actionIDs = Set<UUID>()
      var capturedFrames = Set<UUID>()
      var capturedPixels = Set<String>()
      var modelChecks = 0
      var localChecks = 0
      while ProcessInfo.processInfo.systemUptime - began < 175 {
        try Task.checkCancellation()
        if let error = model.error { throw failure(String(error.prefix(480))) }
        let generation = model.taskGeneration
        guard let workflow = model.guidanceSession.workflow, workflow.id == workflowID,
          model.scene == nil
        else { throw failure("Guide ownership changed") }
        if tour {
          guard pending == nil, workflow.actions.isEmpty, visits.count <= controls.count else {
            throw failure("Explanatory tour unexpectedly armed an action or repeated a stop")
          }
          let index = steps.count
          if visits.indices.contains(index) {
            let visit = visits[index]
            guard
              let mark = model.overlay.presentationDiagnostics.last, mark.panelVisible,
              mark.ownerGeneration == visit.generation, mark.frameID == visit.frame.frameID
            else { throw failure("Tour lost its visible mark") }
            let landing = try await visit.landing.value
            let tip = landing.tip
            let hit = try await page.activate(
              control: controls[index], target: mark.targetRect, inspectOnly: true)
            guard index == 0 || captionEnds.indices.contains(index - 1) else {
              throw failure("The tour advanced before its previous caption finished")
            }
            let timing = markTiming(
              visit, landing: landing, triggeredAt: index == 0 ? sentAt : captionEnds[index - 1],
              capture: index == 0 ? page.submissions[visit.generation]?.began : nil,
              events: model.diagnosticEvents)
            steps.append([
              "trigger": index == 0 ? "send" : "previousCaptionEnd", "timingMS": timing,
              "control": controls[index], "DOMHit": hit,
              "submittedPointerTip": [tip.x, tip.y], "instruction": visit.target.instruction,
            ])
          } else if !model.busy && !model.presentingGuidance {
            // The provider can finish while the last spoken mark is still in flight.
            guard steps.count == controls.count, try await page.state() == "name" else {
              throw failure("Tour ended after \(steps.count) verified controls")
            }
            if completedCaptions.count < visits.count {
              try await Task.sleep(for: .milliseconds(25))
              continue
            }
            guard
              completedCaptions
                == visits.map({ CursorCompanionCoordinator.captionWindow($0.target.instruction) })
            else { throw failure("The written explanations did not finish in the expected order") }
            guard !speech || spoken.count == visits.count else {
              throw failure("Expected native speech progress for every tour stop")
            }
            guard model.diagnosticEvents.contains(where: { $0["event"] == routingEvent }),
              requestedModel.map({ model.guidanceProviderStatus.hasPrefix($0 + " · ") }) ?? true
            else { throw failure("The tour did not use the requested model route") }
            receipt["trace"] = Array(model.diagnosticEvents.suffix(160))
            receipt["sendToLastCaptionMS"] = (captionEnds[controls.count - 1] - sentAt) * 1_000
            receipt["spokenStops"] = spoken.count
            receipt["completedCaptions"] = completedCaptions.count
            receipt["model"] = model.guidanceProviderStatus
            try write(true, "Verified three narrated cursor stops without changing the form")
            return
          }
          try await Task.sleep(for: .milliseconds(25))
          continue
        }
        // Typing revokes the previous generation before the quiet interval
        // expires. That transient generation is never a completed screen check.
        if table || wrongValue, model.guidanceRuntime.isDirty {
          try await Task.sleep(for: .milliseconds(25))
          continue
        }
        // A user need not wait for a streamed plan or narration to finish. Act
        // once the confirmed contour and lease exist. The ordinary run also
        // observes the cursor landing. The immediate run interrupts that flight.
        let dashboardReady = table && pending?.generation == generation
          && pending?.armed != nil && firstContour[generation] != nil
          && (!speech || immediate || firstSpeechRange[generation] != nil)
        if table, let pending, pending.generation == generation, !dashboardReady {
          guard ProcessInfo.processInfo.systemUptime - pending.mounted < 6 else {
            throw failure("Dashboard admission lacked a live lease, visible contour or requested speech")
          }
          try await Task.sleep(for: .milliseconds(12))
          continue
        }
        let finished = !model.busy && !model.presentingGuidance
        if (finished || dashboardReady), previousGeneration != generation {
          let trace = model.diagnosticEvents.filter { $0["generation"] == String(generation) }
            .compactMap { $0["event"] }
          let local = trace.contains("guidance.local.confirmed")
          let first = trace.contains("guidance.first.confirmed")
          let route = trace.contains("guidance.route.confirmed")
          guard !route || local else { throw failure("A navigation route lacked local confirmation") }
          let routed = trace.contains(routingEvent)
          let early = trace.contains("guidance.early.confirmed")
          let provider = requestedModel == nil ? "terra" : "configured"
          let indexed = trace.contains("guidance.index.confirmed")
          let path: String
          if first {
            path = "localNavigation"
          } else if indexed {
            path = "heldScreenIndex"
          } else if early {
            path = "duringHold"
          } else if route {
            path = "route"
          } else {
            path = local ? "local" : provider
          }
          let sent = trace.contains("guidance.provider.turnSubmitted")
          guard dashboardReady || trace.contains("generation.completed"),
            let submitted = page.submissions[generation], submitted.began >= triggeredAt,
            capturedFrames.insert(submitted.frameID).inserted,
            capturedPixels.insert(submitted.digest).inserted
          else { throw failure("Missing fresh, distinct screenshot or admitted check") }
          if first {
            guard local, steps.isEmpty, !voiceTest || page.holdCaptures.contains(where: {
              $0.began < sentAt && $0.frameID != submitted.frameID && $0.digest == submitted.digest
            }) else { throw failure("Local first mark lacked its independent fresh screen check") }
            localChecks += 1
          } else if early || indexed {
            let duringHold = model.diagnosticEvents.contains {
              $0["event"] == "guidance.early.transportSent"
                && ($0["time"].flatMap(Double.init) ?? .infinity) < sentAt
            }
            guard voiceTest, steps.isEmpty, !local, routed, (indexed || duringHold),
              page.holdCaptures.contains(where: {
                $0.began < sentAt && $0.frameID != submitted.frameID && $0.digest == submitted.digest
              })
            else { throw failure("Missing independent hold inference and matching release frame") }
            modelChecks += 1
          } else if local {
            guard !trace.contains(where: { $0.hasPrefix("guidance.model.") }),
              !sent, steps.count > 0, steps.count < controls.count
            else {
              throw failure("Only intermediate steps may use local confirmation without inference")
            }
            localChecks += 1
          } else {
            guard routed, sent,
              requestedModel.map({ model.guidanceProviderStatus.hasPrefix($0 + " · ") }) ?? true
            else {
              throw failure("Missing requested model turn: \(model.guidanceProviderStatus)")
            }
            modelChecks += 1
            receipt["model"] = model.guidanceProviderStatus
          }
          receipt["localConfirmedSteps"] = localChecks
          receipt["freshModelScreenshots"] = modelChecks
          receipt["distinctCheckedScreenshots"] = capturedFrames.count
          receipt["totalScopedCaptures"] = page.captureCount
          if steps.count == controls.count {
            let final = try await page.state()
            guard pending == nil, workflow.phase == .modelReportedComplete,
              workflow.checks.last?.outcome == .goalComplete, final == "saved",
              workflow.actions.count == controls.count
            else {
              throw failure(
                "Expected a final model assessment and saved DOM state, got \(workflow.phase.rawValue) / \(final)"
              )
            }
            if table {
              let events = model.diagnosticEvents.compactMap { $0["event"] }
              guard !events.contains("guidance.manualContinue.requested"),
                events.filter({ $0 == "guidance.userClick.observed" }).count
                  == 3 - (visualOnly ? 1 : 0) - (missed ? 1 : 0),
                events.filter({ $0 == "guidance.release.unobserved" }).count == (visualOnly ? 1 : 0),
                changes.verifiedAutomaticAdvance
              else { throw failure("Dashboard navigation did not advance solely from clicks and typing") }
              receipt["finalDOM"] = ["newRow": "Travel expenses", "status": "Table saved"]
              receipt["injectedChanges"] = changes.counts
              receipt["fieldObservation"] = visualOnly ? "Pinned page thumbnails only" : "Authored edit notifications"
              receipt["firstReleaseOmitted"] = visualOnly
              receipt["explicitContinues"] = 0
            } else {
              receipt["finalDOM"] = [
                "projectName": "Release QA", "protected": false, "status": "Saved public project",
              ]
            }
            let clock = eventClock(model.diagnosticEvents, generation: generation)
            var completion = [
              "actionToCapture": (submitted.began - triggeredAt) * 1_000,
              "actionToVerifiedDOM": (ProcessInfo.processInfo.systemUptime - triggeredAt) * 1_000,
            ]
            if let assessment = clock["guidance.assessment.complete"] {
              completion["actionToAssessment"] = (assessment - triggeredAt) * 1_000
              if let request = clock["guidance.provider.requestStarted"] {
                completion["requestToAssessment"] = (assessment - request) * 1_000
              }
            }
            if let end = clock["generation.completed"] {
              completion["actionToTurnEnd"] = (end - triggeredAt) * 1_000
              completion["sendToTurnEndIncludingFixtureActions"] = (end - sentAt) * 1_000
            }
            receipt["completionTimingMS"] = completion
            receipt["finalModelAssessment"] = "goalComplete"
            receipt["trace"] = Array(model.diagnosticEvents.suffix(160))
            receipt["localStepsArmedUnderOneSecond"] = quickLocalSteps
            if requireEarly, receipt["earlyConfirmedUnderOneSecond"] as? Bool != true {
              throw failure("The first hold-assisted actionable outline missed the 1,000 ms release budget")
            }
            if requireLocal, quickLocalSteps != controls.count - 1 {
              throw failure("Expected every intermediate local action lease and complete visible outline within 1000 ms")
            }
            try write(
              true, "Verified \(controls.count) grounded native marks, form effects, and the saved result")
            return
          }
          guard let admitted = pending, admitted.generation == generation,
            admitted.frame.frameID == submitted.frameID,
            digest(admitted.frame.image) == submitted.digest,
            ScreenEvidenceIdentity(admitted.frame).matches(model.evidence),
            let action = workflow.currentAction, actionIDs.insert(action.id).inserted,
            let mark = model.overlay.presentationDiagnostics.first(where: {
              $0.ownerGeneration == generation && $0.frameID == admitted.frame.frameID
            }), mark.outlineDashed, mark.panelVisible, mark.viewMounted, mark.panelIgnoresMouseEvents, !mark.viewHidden,
            let global = ScreenGuidancePolicy.targetRect(
              admitted.target, in: admitted.frame.screenRect)
          else {
            throw failure("No newly admitted, mounted primary mark for step \(steps.count + 1)")
          }
          let index = steps.count
          if wrongValue, index == (table ? 3 : 1) {
            guard !local, trace.contains("guidance.local.fallback"),
              !trace.contains("guidance.preview.visible"),
              try await page.state() == "wrong", admitted.armed != nil,
              coordinator.manualStep != nil
            else { throw failure("A mismatched value did not trigger a fresh corrective model check") }
            if table {
              try changes.verifyRefresh(model)
              guard firstContour[generation] != nil,
                !requireLocal || quickLocalSteps == 2
              else { throw failure("Dashboard correction lacked the requested verified transitions") }
              receipt["localStepsArmedUnderOneSecond"] = quickLocalSteps
              receipt["rejectedValue"] = "Travel expense"
              receipt["correctiveInstruction"] = String(admitted.target.instruction.prefix(480))
            }
            _ = try await admitted.landing.value
            _ = try await page.activate(control: "name", target: mark.targetRect, inspectOnly: true)
            receipt["trace"] = Array(model.diagnosticEvents.suffix(160))
            try write(true, "Wrong field value rejected locally. Fresh model check marked the field for correction.")
            return
          }
          let control = controls[index]
          guard try await page.state() == control else {
            throw failure("Unexpected public form state")
          }
          let landing: Landing?
          if immediate {
            guard dashboardReady else { throw failure("Missing live dashboard contour") }
            admitted.landing.cancel()
            landing = nil
          } else {
            landing = try await admitted.landing.value
          }
          let raster = try model.overlay.renderMark(id: mark.id)
          let pixels = try ManualGuidanceLiveAcceptance.annotationRasterMetrics(
            raster, expectedTarget: mark.targetRect, shape: mark.shape)
          guard pixels.verified,
            let png = NSBitmapImageRep(cgImage: raster.image).representation(
              using: .png, properties: [:])
          else { throw failure("The native mark raster was incomplete") }
          try png.write(
            to: output.appendingPathComponent("mark-\(index + 1).png"), options: .withoutOverwriting
          )
          pending = nil
          previousGeneration = generation
          let point = CGPoint(x: global.midX, y: global.midY)
          let manual = coordinator.manualStep?.id
          let click = coordinator.clickObservationLeaseID
          guard let lease = admitted.armed, lease.time >= admitted.mounted,
            (manual == nil) != (click == nil), (manual ?? click) == lease.id
          else { throw failure("The admitted coordinator lease was absent or replaced") }
          let target = mark.targetRect
          receipt["lastAttempt"] =
            [
              "control": control, "generation": generation,
              "instruction": String(admitted.target.instruction.prefix(480)),
              "confirmationPath": path,
              "target": [target.minX, target.minY, target.width, target.height],
            ] as [String: Any]
          let omitClick = missed && control == "create"
          var nextTrigger: TimeInterval?
          if table {
            guard (control == "name") == (manual != nil) else {
              throw failure("Expected click navigation and a text-entry lease for the field")
            }
            if control == "save" { try changes.verifyRefresh(model) }
            if omitClick {
              try await changes.observePixels(in: page, model: model)
              nextTrigger = ProcessInfo.processInfo.systemUptime
            } else if let click {
              let down = ProcessInfo.processInfo.systemUptime
              nextTrigger = down
              coordinator.receiveMouseDown(
                at: point, timestamp: down,
                eventTargetPID: fixturePID, handlingWindowID: nil, lease: click)
              guard coordinator.hasInteractionHandoff else {
                throw failure("The dashboard mouse-down did not own its target")
              }
            }
          }
          let fixtureAction = nextTrigger ?? ProcessInfo.processInfo.systemUptime
          let waitingForName = unnamed && control == "name"
          let delayEditor = delayed && control == "create"
          let hit = try await page.activate(
            control: control, target: target, inspectOnly: waitingForName,
            wrongValue: wrongValue, delayEditor: delayEditor)
          if delayEditor, let click {
            // Release while the old page is still visible. The new editor appears
            // later with a visual change only, as on a slow client-rendered page.
            guard try await page.state() == "create" else {
              throw failure("Delayed editor did not leave the original control visible")
            }
            coordinator.receiveMouseUp(
              at: point, timestamp: ProcessInfo.processInfo.systemUptime,
              eventTargetPID: fixturePID, handlingWindowID: nil, lease: click)
            let deadline = ContinuousClock.now + .seconds(3)
            while try await page.state() == "create" {
              guard ContinuousClock.now < deadline, pending == nil,
                coordinator.clickObservationLeaseID == nil || coordinator.hasInteractionHandoff
              else { throw failure("The old control was rearmed or the editor never appeared") }
              try await Task.sleep(for: .milliseconds(12))
            }
            guard try await page.state() == "name" else {
              throw failure("Delayed click did not reveal the blank editor")
            }
            receipt["editorObservedAfterClickMS"] =
              (ProcessInfo.processInfo.systemUptime - fixtureAction) * 1_000
            if !silent { try changes.signal(.visualChange, model: model) }
          }
          if table, control == "name", !waitingForName {
            try await changes.typeName(in: page, model: model, wrongValue: wrongValue)
          }
          let resulting = try await page.state()
          let expected: String
          if waitingForName {
            expected = "name"
          } else if wrongValue && control == "name" {
            expected = "wrong"
          } else {
            expected = index + 1 == controls.count ? "saved" : controls[index + 1]
          }
          guard resulting == expected else {
            throw failure("Control did not cause the intended DOM state change")
          }
          var timing = markTiming(
            admitted, landing: landing, triggeredAt: triggeredAt, capture: submitted.began,
            events: model.diagnosticEvents)
          if speech && !immediate {
            guard let spokenAt = firstSpeechRange[generation], spokenAt >= triggeredAt else {
              throw failure("Expected native speech progress for the confirmed action")
            }
            timing["triggerToFirstNativeSpeechRange"] = (spokenAt - triggeredAt) * 1_000
          }
          guard let contour = firstContour[generation], contour >= triggeredAt else {
            throw failure("No complete confirmed outline appeared in the native presentation tree")
          }
          timing["triggerToPresentedContour"] = (contour - triggeredAt) * 1_000
          let confirmedAt = max(contour, lease.time)
          let confirmed = (confirmedAt - triggeredAt) * 1_000
          timing["triggerToConfirmedOutline"] = confirmed
          if voiceTest, index == 0 {
            guard lease.time >= sentAt, admitted.mounted >= sentAt else {
              throw failure("The first admission preceded key release")
            }
            timing["releaseToConfirmedOutline"] = confirmed
            receipt["earlyConfirmedUnderOneSecond"] = (early || indexed || first) && confirmed < 1_000
            receipt["settingsTiming"] = model.lastVoiceMarkTiming ?? "Not sampled before interaction"
          }
          if table, requireLocal, local, index > 0, !immediate,
            !(0..<1_000).contains(timing["triggerToCursorEdge"] ?? .infinity)
          {
            throw failure("The cursor did not reach the confirmed control within one second.")
          }
          if index > 0, local, (0..<1_000).contains(confirmed) { quickLocalSteps += 1 }
          triggeredAt = nextTrigger ?? ProcessInfo.processInfo.systemUptime
          if table {
            if omitClick {
              // No authored event identifies the click or page transition.
              // Only a second real thumbnail reaches the live detector.
              try await changes.observePixels(in: page, model: model)
            } else if let click, !delayEditor {
              try changes.signal(.layoutChanged, model: model)
              if !visualOnly || index != 0 {
                coordinator.receiveMouseUp(
                  at: point, timestamp: ProcessInfo.processInfo.systemUptime,
                  eventTargetPID: fixturePID, handlingWindowID: nil, lease: click)
              }
            } else if manual != nil {
              triggeredAt = changes.lastEdit
            }
          } else if wrongValue, manual != nil {
            try changes.signal(.typing, model: model)
          } else if let manual {
            coordinator.continueManualStep(id: manual)
          } else if let click {
            coordinator.receiveMouseDown(
              at: point, timestamp: ProcessInfo.processInfo.systemUptime,
              eventTargetPID: fixturePID, handlingWindowID: nil, lease: click)
            coordinator.receiveMouseUp(
              at: point, timestamp: ProcessInfo.processInfo.systemUptime,
              eventTargetPID: fixturePID, handlingWindowID: nil, lease: click)
          }
          let continuation: String
          if waitingForName {
            continuation = "awaitingUserValue"
          } else if omitClick {
            continuation = "screenPixelsOnly"
          } else if manual != nil {
            continuation = table || wrongValue ? "observedTyping" : "explicitContinue"
          } else {
            continuation = visualOnly && index == 0 ? "releaseUnobserved" : "pointer"
          }
          var step: [String: Any] = [
            "control": control, "generation": generation,
            "confirmationPath": path,
            "frameID": admitted.frame.frameID.uuidString, "screenshotSHA256": submitted.digest,
            "target": [target.minX, target.minY, target.width, target.height], "DOMHit": hit,
            "freshState": resulting, "dashed": mark.outlineDashed,
            "continuation": continuation,
            "trigger": index == 0 ? (voiceTest ? "keyRelease" : "send") : "previousAction", "timingMS": timing,
            "nativeMarkLatencyMS": (mark.createdAt - submitted.began) * 1_000,
            "nativeOutlinePixels": pixels.opaqueOutlinePixels,
          ]
          if let landing { step["submittedPointerTip"] = [landing.tip.x, landing.tip.y] }
          if table {
            if !waitingForName {
              timing["confirmedToFixtureAction"] = (fixtureAction - confirmedAt) * 1_000
              let clock = eventClock(model.diagnosticEvents, generation: generation)
              step["actedBeforeTurnEnd"] = (clock["generation.completed"] ?? .infinity) > fixtureAction
            }
            step["timingMS"] = timing
          }
          if !local && !early && !indexed {
            step["modelFrameID"] = submitted.frameID.uuidString
            step["modelScreenshotSHA256"] = submitted.digest
            step["modelTarget"] = step["target"]
          }
          steps.append(step)
          if waitingForName {
            receipt["trace"] = Array(model.diagnosticEvents.suffix(160))
            receipt["localStepsArmedUnderOneSecond"] = quickLocalSteps
            receipt["finalDOM"] = ["status": "Blank editor awaiting the user's table name"]
            let events = model.diagnosticEvents.compactMap { $0["event"] }
            guard !events.contains("guidance.manualContinue.requested"),
              events.filter({ $0 == "guidance.userClick.observed" }).count
                == 2 - (visualOnly ? 1 : 0) - (missed ? 1 : 0),
              !requireEarly || receipt["earlyConfirmedUnderOneSecond"] as? Bool == true,
              !requireLocal || quickLocalSteps == 2
            else { throw failure("The blank-field walkthrough missed a timing or automatic progression check") }
            receipt["explicitContinues"] = 0
            try write(true, "Verified navigation to the empty table name field without inventing or entering a value.")
            return
          }
        }
        try await Task.sleep(for: .milliseconds(table ? 12 : 75))
      }
      throw failure("The public browser workflow timed out")
    } catch {
      try write(false, String(error.localizedDescription.prefix(600)))
      throw error
    }
  }

  /// Supply recognition events only. Capture, inference, release, final transcript
  /// handling, target admission and rendering use the production path.
  private static func submitAuthoredVoice(
    model: AppModel, page: PublicPage, unnamed: Bool, exact: Bool, hasAdmission: () -> Bool
  ) async throws -> (release: TimeInterval, timing: [String: Any]) {
    let dashboardQuestion = unnamed
      ? "How do I create a new table?" : "How do I create a new table named Travel expenses?"
    let projectQuestion = exact
      ? "Help me name this public project Release QA, turn off Protect data, and save it."
      : "I want this project to be called Release QA with Protect data turned off and the result saved. Please guide me through it one step at a time."
    let question = page.table ? dashboardQuestion : projectQuestion
    model.input = ""
    model.earlyVoiceConsent = { true }
    model.voice.usesAuthoredRecognition = true
    page.holding = true
    let down = ProcessInfo.processInfo.systemUptime
    model.beginPushToTalk()
    guard let id = model.voice.authoredSessionID else {
      throw failure("Push-to-talk did not start")
    }
    let words = question.split(separator: " ")
    for end in 1...words.count {
      // Independent of provider progress. Never stretch the hold to meet the budget.
      try await Task.sleep(for: .milliseconds(page.table ? 300 : 333))
      guard model.pushToTalkActive else { throw failure("Voice hold ended prematurely") }
      model.voice.acceptTranscript(
        id: id, text: words.prefix(end).joined(separator: " "), final: false)
    }
    let lastPartial = ProcessInfo.processInfo.systemUptime
    try await Task.sleep(for: .milliseconds(page.table ? 90 : 150))
    guard !hasAdmission(), model.overlay.presentationDiagnostics.isEmpty else {
      throw failure("A mark appeared before release")
    }
    page.holding = false
    let sentAt = ProcessInfo.processInfo.systemUptime
    model.endPushToTalk()
    try await Task.sleep(for: .milliseconds(130))
    let final = ProcessInfo.processInfo.systemUptime
    model.voice.acceptTranscript(id: id, text: question, final: true)
    let timing: [String: Any] = [
      "question": question, "partials": words.count,
      "holdMS": (sentAt - down) * 1_000,
      "lastPartialBeforeReleaseMS": (sentAt - lastPartial) * 1_000,
      "recognitionTailMS": (final - sentAt) * 1_000,
      "holdCaptures": page.holdCaptures.map { [
        "frameID": $0.frameID.uuidString, "screenshotSHA256": $0.digest,
        "beforeReleaseMS": (sentAt - $0.began) * 1_000,
      ] as [String: Any] },
    ]
    return (sentAt, timing)
  }

  private static func submittedTip() -> CGPoint? {
    guard let window = NSApp.windows.first(where: {
      $0.isVisible && $0.identifier?.rawValue == "org.opencompanion.cursor"
    }), let view = window.contentView as? CursorCompanionView,
      let local = view.submittedBodyTip
    else { return nil }
    return window.convertPoint(toScreen: view.convert(local, to: nil))
  }

  /// Measure the actual rotated glyph, independently of the motion planner.
  /// Require sustained contact outside the clickable area, not a passing frame.
  private static func verifyPointing(
    _ cursor: CursorCompanionCoordinator, at target: CGRect, sample: () -> Void
  ) async throws -> Landing
  {
    let deadline = ContinuousClock.now + .seconds(4)
    var consecutive = 0
    var reachedEdge: TimeInterval?
    var firstContact: TimeInterval = 0
    while ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(25))
      sample()
      guard !cursor.snapshot.following, let tip = submittedTip() else {
        consecutive = 0
        continue
      }
      // Measure arrival separately from finishing the hand-drawn outline.
      if reachedEdge == nil, target.insetBy(dx: -8, dy: -8).contains(tip),
        !target.insetBy(dx: 8, dy: 8).contains(tip)
      {
        reachedEdge = ProcessInfo.processInfo.systemUptime
      }
      let edges = [
        CGPoint(x: target.midX, y: target.minY - 5),
        CGPoint(x: target.midX, y: target.maxY + 5),
        CGPoint(x: target.minX - 5, y: target.midY),
        CGPoint(x: target.maxX + 5, y: target.midY),
      ]
      if edges.contains(where: { hypot(tip.x - $0.x, tip.y - $0.y) <= 3 }) {
        if consecutive == 0 { firstContact = ProcessInfo.processInfo.systemUptime }
        consecutive += 1
        if consecutive >= 5, let reachedEdge {
          return Landing(tip: tip, reachedEdge: reachedEdge, firstContact: firstContact)
        }
      } else {
        consecutive = 0
      }
    }
    throw failure("The visible teaching cursor did not settle beside the verified control.")
  }

  fileprivate static func failure(_ message: String) -> ProviderError { .message(message) }
  fileprivate static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}

@MainActor private final class PublicPage {
  struct Submission {
    let frameID: UUID
    let digest: String
    let began: TimeInterval
  }
  let window: NSPanel
  private let view: WKWebView
  private let output: URL
  private let displayID: CGDirectDisplayID
  private(set) var captureCount = 0
  var holding = false
  private(set) var holdCaptures: [Submission] = []
  private(set) var submissions: [UInt64: Submission] = [:]

  let table: Bool

  init(output: URL, table: Bool) throws {
    self.table = table
    guard let screen = NSScreen.main,
      let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    else { throw OwnedBrowserGuidanceAcceptance.failure("An app-owned window requires a display") }
    self.output = output
    displayID = display.uint32Value
    let area = screen.visibleFrame
    let width = min(900, floor(area.width))
    let height = min(690, floor(area.height))
    guard width >= 720, height >= 590 else {
      throw OwnedBrowserGuidanceAcceptance.failure("The public viewport is too small")
    }
    let frame = CGRect(
      x: floor(area.midX - width / 2), y: floor(area.midY - height / 2), width: width,
      height: height)
    window = AnnotationPanel(
      contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.hidesOnDeactivate = false
    window.ignoresMouseEvents = true
    window.level = .floating
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    view = WKWebView(frame: CGRect(origin: .zero, size: frame.size), configuration: configuration)
    window.contentView = view
    window.orderFrontRegardless()
  }

  func load(_ html: String) async throws {
    view.loadHTMLString(html, baseURL: nil)
    let deadline = ProcessInfo.processInfo.systemUptime + 12
    repeat {
      try await Task.sleep(for: .milliseconds(80))
      if !view.isLoading, (try? await state()) == (table ? "tables" : "name") { return }
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw OwnedBrowserGuidanceAcceptance.failure("The isolated public form failed to load")
  }

  // Exercise the production local change detector with real page pixels.
  // No DOM value or keyboard event reaches the observer in this variant.
  func thumbnail() async throws -> GuidanceObservationFrame {
    let config = WKSnapshotConfiguration()
    config.rect = view.bounds
    config.afterScreenUpdates = true
    let snapshot = try await view.takeSnapshot(configuration: config)
    guard let image = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let plan = GuidanceObservationSamplingPlan(source: view.bounds, containing: view.bounds)
    else { throw OwnedBrowserGuidanceAcceptance.failure("Missing observation image") }
    let width = plan.width, height = plan.height
    var data = Data(count: width * height * 4)
    try data.withUnsafeMutableBytes { bytes in
      guard let context = CGContext(
        data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw OwnedBrowserGuidanceAcceptance.failure("Missing observation context") }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    let time = ProcessInfo.processInfo.systemUptime
    guard let frame = GuidanceObservationFrame(
      width: width, height: height, contentTime: time, receivedAt: time, pixels: data)
    else { throw OwnedBrowserGuidanceAcceptance.failure("Invalid observation thumbnail") }
    return frame
  }

  func capture(generation: UInt64? = nil) async throws -> ScreenEvidence {
    let began = ProcessInfo.processInfo.systemUptime
    let duringHold = holding
    guard captureCount < 12, view.window === window, window.isVisible else {
      throw OwnedBrowserGuidanceAcceptance.failure(
        "Scoped browser capture budget or window identity changed")
    }
    let config = WKSnapshotConfiguration()
    config.rect = view.bounds
    config.afterScreenUpdates = true
    let snapshot = try await view.takeSnapshot(configuration: config)
    guard let cgImage = snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil),
      cgImage.width <= 4096, cgImage.height <= 4096,
      let jpeg = NSBitmapImageRep(cgImage: cgImage).representation(
        using: .jpeg, properties: [.compressionFactor: 0.8])
    else { throw OwnedBrowserGuidanceAcceptance.failure("The isolated browser snapshot failed") }
    try Task.checkCancellation()
    captureCount += 1
    let frameID = UUID()
    let width = cgImage.width
    let height = cgImage.height
    let context = CaptureGroundingContext.make(
      frameID: frameID, foregroundName: "Public browser", imageWidth: width, imageHeight: height,
      accessibility: .init(candidates: [], status: "Screenshot only."), ocr: [])
    if duringHold {
      holdCaptures.append(.init(
        frameID: frameID, digest: OwnedBrowserGuidanceAcceptance.digest(jpeg), began: began))
    } else if let generation {
      guard submissions[generation] == nil else {
        throw OwnedBrowserGuidanceAcceptance.failure("A screen check reused its generation")
      }
      submissions[generation] = .init(
        frameID: frameID, digest: OwnedBrowserGuidanceAcceptance.digest(jpeg), began: began)
    }
    try jpeg.write(
      to: output.appendingPathComponent("public-frame-\(captureCount).jpg"),
      options: .withoutOverwriting)
    return ScreenEvidence(
      frameID: frameID, revision: UInt64(captureCount), capturedAt: began,
      displayID: displayID, foregroundPID: OwnedBrowserGuidanceAcceptance.scopeID,
      foregroundName: "Public browser",
      screenRect: window.frame, image: jpeg, semanticText: context.text, imageWidth: width,
      imageHeight: height)
  }

  // This oracle's answers are never included in any model input. Only the
  // pinned form and its normal event handlers live in this web content world.
  func state() async throws -> String {
    if table {
      let result = try await view.callAsyncJavaScript(
        """
        const id = key => document.getElementById(key);
        const visible = [...document.querySelectorAll('section:not([hidden])')];
        if (document.title !== 'Public workspace' || visible.length !== 1) return 'unexpected';
        const rows = [...id('rows').children].map(row => row.textContent);
        const saved = id('saved').textContent;
        switch (visible[0].id) {
          case 'overview': return 'tables';
          case 'library':
            if (!saved && rows.length === 2) return 'create';
            if (saved === 'Table saved' && rows.length === 3 && rows[0] === 'Travel expenses')
              return 'saved';
            break;
          case 'editor':
            if (!id('name').value && id('save').disabled) return 'name';
            if (id('name').value === 'Travel expenses' && !id('save').disabled) return 'save';
            if (id('name').value === 'Travel expense' && !id('save').disabled) return 'wrong';
        }
        return 'unexpected';
        """, contentWorld: .page)
      return result as? String ?? "unavailable"
    }
    let result = try await view.callAsyncJavaScript(
      """
      const form = document.querySelector('#project');
      if (document.title !== 'OpenCompanion Public Guide' || !form) return 'unavailable';
      const name = form.querySelector('#name').value;
      const protect = form.querySelector('#protect').checked;
      const saved = form.querySelector('#saved').textContent;
      if (!name && protect && !saved) return 'name';
      if (name === 'Release QB' && protect && !saved) return 'wrong';
      if (name === 'Release QA' && protect && !saved) return 'protect';
      if (name === 'Release QA' && !protect && !saved) return 'save';
      if (name === 'Release QA' && !protect && saved === 'Saved public project') return 'saved';
      return 'unexpected';
      """, contentWorld: .page)
    return result as? String ?? "unavailable"
  }

  func appendToFocusedField(_ character: Character) async throws {
    let result = try await view.callAsyncJavaScript(
      """
      const field = document.activeElement;
      if (field !== document.getElementById('name')) return false;
      field.value += character;
      field.dispatchEvent(new InputEvent('input', {
        bubbles: true, inputType: 'insertText', data: character
      }));
      return true;
      """, arguments: ["character": String(character)], contentWorld: .page)
    guard result as? Bool == true else {
      throw OwnedBrowserGuidanceAcceptance.failure("Typing lost the verified table field")
    }
  }

  func activate(
    control: String, target: CGRect, inspectOnly: Bool = false, wrongValue: Bool = false,
    delayEditor: Bool = false
  ) async throws -> [String: Any] {
    let result = try await view.callAsyncJavaScript(
      """
      const form = document.querySelector('#project');
      const expected = table ? document.getElementById(control) : control === 'save' ? form.querySelector('button[type=submit]') : form.querySelector('#' + control);
      const hit = document.elementFromPoint(x, y);
      if (!expected || !hit || (hit !== expected && hit.closest('label')?.control !== expected)) return null;
      const own = expected.getBoundingClientRect();
      let region = own;
      if (hit !== expected) {
        const label = hit.closest('label');
        const range = document.createRange();
        range.selectNodeContents(label);
        region = range.getBoundingClientRect();
      }
      const contains = (r, a, b) => a >= r.left && a < r.right && b >= r.top && b < r.bottom;
      if (!contains(region, x, y) || w > Math.max(region.width, own.width) * 1.65 + 24 ||
          h > Math.max(region.height, own.height) * 1.65 + 20) return null;
      if (inspectOnly) return { tag: hit.tagName, actualControl: control, hitPoint: [x, y] };
      if (delayEditor) {
        const original = expected.onclick;
        expected.onclick = function (event) {
          expected.onclick = original;
          setTimeout(() => original.call(expected, event), 420);
        };
      }
      hit.click();
      if (control === 'name') {
        expected.focus();
        if (table) return { tag: hit.tagName, actualControl: control, hitPoint: [x,y],
                            nativeCSSBounds: [own.x, own.y, own.width, own.height] };
        expected.value = wrongValue ? 'Release QB' : 'Release QA';
        expected.dispatchEvent(new Event('input', { bubbles: true }));
        expected.dispatchEvent(new Event('change', { bubbles: true }));
      }
      return { tag: hit.tagName, actualControl: control, hitPoint: [x,y],
               nativeCSSBounds: [own.x, own.y, own.width, own.height] };
      """,
      arguments: [
        "table": table, "wrongValue": wrongValue, "inspectOnly": inspectOnly, "control": control, "x": target.midX, "y": target.midY,
        "w": target.width, "h": target.height, "delayEditor": delayEditor,
      ], contentWorld: .page)
    guard let details = result as? [String: Any] else {
      throw OwnedBrowserGuidanceAcceptance.failure(
        "The confirmed target missed the \(control) control")
    }
    return details
  }
}

/// Only the event metadata is authored. Rechecks must obtain the new pixels
/// through the scoped capture callback and pass normal target admission.
@MainActor private final class TableChanges {
  let visualOnly: Bool
  init(visualOnly: Bool) { self.visualOnly = visualOnly }
  private var editGeneration: UInt64?
  private(set) var counts: [String: Int] = [:]
  private(set) var lastEdit: TimeInterval = 0
  private(set) var verifiedAutomaticAdvance = false

  func signal(_ reason: GuidanceObservationEvent.Reason, model: AppModel) throws {
    guard let scope = model.activeGuidanceObservationScope else {
      throw OwnedBrowserGuidanceAcceptance.failure("The dashboard lost its live observation scope")
    }
    counts[reason.rawValue, default: 0] += 1
    model.liveObserver.receive(reason: reason, scope: scope, timestamp: ProcessInfo.processInfo.systemUptime)
  }

  func observePixels(in page: PublicPage, model: AppModel) async throws {
    guard let scope = model.activeGuidanceObservationScope else {
      throw OwnedBrowserGuidanceAcceptance.failure("Missing page observation scope")
    }
    model.liveObserver.receiveFrame(try await page.thumbnail(), scope: scope)
  }

  func typeName(in page: PublicPage, model: AppModel, wrongValue: Bool) async throws {
    editGeneration = model.taskGeneration
    let initialChecks = page.submissions.count
    guard let scope = model.activeGuidanceObservationScope else {
      throw OwnedBrowserGuidanceAcceptance.failure("Missing field observation scope")
    }
    if visualOnly {
      model.liveObserver.receiveFrame(try await page.thumbnail(), scope: scope)
    } else {
      try signal(.focusChanged, model: model)
    }
    // The form enables Save for either value. The guide must independently
    // detect the missing final letter before admitting a Save instruction.
    let value = wrongValue ? "Travel expense" : "Travel expenses"
    for character in value {
      try await Task.sleep(for: .milliseconds(65))
      lastEdit = ProcessInfo.processInfo.systemUptime
      try await page.appendToFocusedField(character)
      if visualOnly {
        model.liveObserver.receiveFrame(try await page.thumbnail(), scope: scope)
      } else {
        try signal(.typing, model: model)
        try signal(.visualChange, model: model)
      }
    }
    guard page.submissions.count == initialChecks else {
      throw OwnedBrowserGuidanceAcceptance.failure("A fresh check interrupted a continuous edit")
    }
  }

  func verifyRefresh(_ model: AppModel) throws {
    guard let editGeneration, model.taskGeneration != editGeneration,
      model.diagnosticEvents.contains(where: {
        $0["event"] == "guidance.live.freshCheck"
          && ($0["time"].flatMap(Double.init) ?? 0) >= lastEdit
      })
    else { throw OwnedBrowserGuidanceAcceptance.failure("Typing did not trigger a fresh screen check") }
    verifiedAutomaticAdvance = true
  }
}
