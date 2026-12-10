import AppKit
import Combine
import QuartzCore
@preconcurrency import ScreenCaptureKit

struct CursorCompanionTiming: Codable {
  var firstPreviewMS: Double?
  var firstCompleteTextMS: Double?
  var firstGlyphRenderSubmissionMS: Double?
}

enum SceneCursorVisitEndReason: String, Codable, Sendable {
  case preferencesDisabled, repliesDisabled, displayChanged, suspended
  case newInput, newResponse, generationCancelled, inputEnded
  case responseCompleted, captionDismissed, presentationCleared, shutdown
  case narrationContextChanged, nativeNarrationFinished, narrationAbandoned, localCaptionCompleted
  case replacedByNewVisit, explicitCancellation, explicitScopedCancellation, screenGuidanceStarted
  case authorityUnavailable, boundsObserverUnavailable, hostBoundsUnavailable
  case authorityChangedDuringBoundsRead, pointOrBoundsInvalid, pointExcluded,
    projectionUpdateRejected
}

struct CursorCompanionSnapshot: Codable {
  let generation: UInt64?
  let phase: String
  let text: String
  let frame: CGRect
  let bodyCenter: CGPoint
  let visible: Bool
  let ignoresMouseEvents: Bool
  let canBecomeKey: Bool
  let following: Bool
  let displayLinkRunning: Bool
  let callbacks: Int
  let p95CallbackIntervalMS: Double
  let timing: CursorCompanionTiming
}

/// Presentation owns its own clock. Mouse movement never captures a screen,
/// queries Accessibility, calls a provider, or changes the actual system cursor.
@MainActor final class CursorCompanionCoordinator: NSObject {
  private enum Stage { case input, response }
  private struct Guidance {
    let motion: GuidancePointerMotion
    let began: TimeInterval
    let expires: TimeInterval
    let evidence: ScreenEvidenceIdentity
    let labelFrame: CGRect
    let fullyVisibleLabel: String?
    let explanatory: Bool
  }

  private struct Preview {
    let motion: GuidancePreviewMotion
    let evidence: ScreenEvidenceIdentity
    let began: TimeInterval
    let expires: TimeInterval
  }

  private let panel: CursorCompanionPanel
  private let view = CursorCompanionView(frame: CGRect(x: 0, y: 0, width: 80, height: 60))
  private weak var model: AppModel?
  // With a workspace the notch owns the idle cursor. Standalone previews
  // have no Clear control and use the short reading hold instead.
  private weak var workspace: LessonWorkspace?
  private var keepsReply: Bool { workspace != nil && stage == .response }
  private let exclusionFrames: () -> [CGRect]
  let observesPointer: Bool
  private let guidanceForegroundPID: () -> pid_t?
  private var preferences: CursorCompanionPreferences
  // An unordered acceptance panel has no display link. Its clock drives the
  // same frame update against a fixed display without observing the desktop.
  private let fixtureDisplay: CGRect?
  private var fixtureMounted = false
  private var fixtureClock: Task<Void, Never>?
  private var mounted: Bool { fixtureDisplay == nil ? panel.isVisible : fixtureMounted }
  private var subscriptions = Set<AnyCancellable>()
  private var globalMouse: Any?
  private var localMouse: Any?
  private var link: CADisplayLink?
  private var scheduledUpdate = false
  private var suspended = false
  private var pointer: CGPoint
  private var x = NotchSpring(0, frequency: 38)
  private var y = NotchSpring(0, frequency: 38)
  private var heading = CursorHeading()
  private var initialized = false
  private var lastTick = 0.0
  private var intervals: [Double] = []
  private var generation: UInt64?
  private var watermark: UInt64 = 0
  private var stage: Stage?
  private var isGuidance = false
  private var guidanceVisibilitySuspended = false
  private var showingGuidanceExplanation = false
  private var guidanceCaptionActive = false
  private var guidanceExplanationEvidence: ScreenEvidenceIdentity?
  private var phase = NotchActivityPhase.idle
  private var reveal = CursorTextReveal()
  private var narration: CursorNarrationCaption?
  /// Full prefix length before the rolling caption window clips older words.
  var onNarrationReveal: ((VoiceNarrationContext, Int) -> Void)?
  var onNarrationCaptionCompleted: ((VoiceNarrationContext) -> Void)?
  private var highestAcceptedPreviewID: Int?
  private var guidance: Guidance?
  private var preview: Preview?
  private var sceneVisit: SceneCursorVisit?
  var lessonBoardFrames: () -> [CGRect] = { [] }

  /// Ease longer journeys separately from individual glyphs. The short
  /// tracking filter smooths discrete labels without trailing the board ink.
  private struct LessonPen {
    let origin: CGPoint
    let began: TimeInterval
    var tip: CGPoint?
    var sampledTip: CGPoint?

    mutating func sample(elapsed: TimeInterval, reduced: Bool) -> CGPoint? {
      guard let tip else { return nil }
      let previous = sampledTip ?? tip
      let fraction = reduced ? 1 : 1 - exp(-elapsed / 0.012)
      sampledTip = CGPoint(
        x: previous.x + (tip.x - previous.x) * fraction,
        y: previous.y + (tip.y - previous.y) * fraction)
      return sampledTip
    }

    func progress(at now: TimeInterval, reduced: Bool) -> CGFloat {
      if reduced { return 1 }
      let t = min(1, max(0, (now - began) / 0.20))
      return t * t * (3 - 2 * t)
    }
  }
  private var pen: LessonPen?

  /// Temporarily borrow the existing cursor. Narration and scene projection
  /// continue underneath, so release always returns to the newest live focus.
  func writeLesson(at point: CGPoint?, generation: UInt64) {
    guard generation == self.generation, generation == model?.taskGeneration,
      stage == .response, !isGuidance, guidance == nil,
      preferences.enabled, preferences.showReplies, !suspended
    else { return }
    if let point {
      guard point.x.isFinite, point.y.isFinite,
        (fixtureDisplay.map { $0.contains(point) }
          ?? NSScreen.screens.contains { $0.frame.contains(point) })
      else { return }
    }
    guard point != pen?.tip else { return }
    if point == nil, let context = narration?.context { model?.lessonPenReleased(context) }
    let transition: Bool
    if let point, let previous = pen?.tip {
      transition = hypot(point.x - previous.x, point.y - previous.y) > 65
    } else {
      transition = true
    }
    if transition {
      pen = LessonPen(origin: lastBodyCenter, began: ProcessInfo.processInfo.systemUptime, tip: point)
      cancelDismissal()
      view.cancelCaptionDismissal()
    } else {
      pen?.tip = point
    }
    // Coalesce incoming baseline samples on the same display link as the scene.
    if transition || !mounted { renderNow() }
    wake()
  }
  // A completed beat releases every scene lease immediately. Keep only the
  // painted position while waiting for streamed geometry. A real mouse move,
  // turn completion or cancellation always releases the stationary pose.
  private var resumeAfterBeat: TimeInterval = 0 {
    didSet { if resumeAfterBeat == 0 { awaitingTeachingStep = false } }
  }
  private var awaitingTeachingStep = false
  private var holdingBetweenSteps: Bool {
    awaitingTeachingStep && !reduceMotion && generation == model?.taskGeneration
      && (model?.busy == true || model?.presentingExplanation == true)
  }
  private struct Handoff {
    let context: VoiceNarrationContext
    let focusID: String
    let velocity: CGPoint
    let began: TimeInterval
  }
  private var handoff: Handoff?
  /// Returns the current own-scene panel only while this exact narration and
  /// presentation lease is active. Absence revokes the visit, never the caption.
  var sceneNodeVisitBounds: ((SceneFocusAuthority) -> CGRect?)?
  /// Optional lifecycle observation. The old owner is revoked before delivery;
  /// callers that record a trace remain responsible for bounding their storage.
  var onSceneNodeVisitEnded: ((SceneFocusAuthority, SceneCursorVisitEndReason) -> Void)?
  private(set) var lastSceneNodeVisitEndReason: SceneCursorVisitEndReason?
  var sceneNodeVisitAuthority: SceneFocusAuthority? { sceneVisit?.authority }
  var sceneNodeVisitTargetPoint: CGPoint? { sceneVisit?.target }
  private var lastPlacement: CursorCompanionPlacement?
  private var lastRequestedWindowFrame: CGRect?
  private var dismissal: TimeInterval?
  private var dismissalTask: Task<Void, Never>?
  private var visibleText = ""
  private var firstGlyphRecorded = false
  private var wordSerial: UInt64 = 0
  private var word: CursorCaptionWord?
  private var lastBodyCenter = CGPoint.zero
  private var lastBodyVelocity = CGPoint.zero
  private var hasRenderedBody = false
  private var syntheticReduceMotion: Bool?
  private var beganAt = 0.0
  private var timing = CursorCompanionTiming()

  init(
    model: AppModel, observePointer: Bool = true,
    preferences: CursorCompanionPreferences? = nil,
    workspace: LessonWorkspace? = nil,
    fixture: (display: CGRect, foregroundPID: pid_t)? = nil,
    exclusionFrames: @escaping () -> [CGRect] = { [] },
    guidanceForegroundPID: @escaping () -> pid_t? = {
      NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
  ) {
    precondition(fixture == nil || !observePointer)
    self.workspace = workspace
    self.model = model
    fixtureDisplay = fixture?.display
    self.preferences = preferences ?? CursorCompanionPreferences.load()
    if let fixture {
      pointer = CGPoint(x: fixture.display.midX, y: fixture.display.midY)
      self.guidanceForegroundPID = { fixture.foregroundPID }
    } else {
      pointer = NSEvent.mouseLocation
      self.guidanceForegroundPID = guidanceForegroundPID
    }
    observesPointer = observePointer
    self.exclusionFrames = exclusionFrames
    panel = CursorCompanionPanel(
      contentRect: CGRect(x: 0, y: 0, width: 80, height: 60),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    super.init()
    panel.identifier = NSUserInterfaceItemIdentifier("org.opencompanion.cursor")
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = true
    // Above the own explanation surface, even when that panel mounted later.
    // This remains passive and below the notch/status-bar presentation level.
    panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.isReleasedWhenClosed = false
    panel.contentView = view
    workspace?.onClearReply = { [weak self] in self?.returnToDock() }
    workspace?.onDockGeometryChanged = { [weak self] in
      // A stationary mouse can be inside a resizing dashboard after the
      // display link has gone to sleep. Re-evaluate placement on that frame.
      self?.wake()
    }
    model.onGuidancePreview = { [weak self] generation, bounds in
      self?.previewGuidance(generation: generation, bounds: bounds)
    }
    model.objectWillChange.sink { [weak self] in
      MainActor.assumeIsolated { self?.scheduleModelUpdate() }
    }.store(in: &subscriptions)
    if fixtureDisplay != nil {
      syntheticReduceMotion = false
      pointerMoved(to: pointer)
      return
    }
    NotificationCenter.default.publisher(for: .cursorCompanionPreferencesDidChange).sink {
      [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.preferences = .load()
        self.workspace?.setCursorReplyVisible(self.keepsReply && self.preferences.enabled)
        if !self.preferences.enabled || !self.preferences.showReplies {
          self.endSceneNodeVisit(
            reason: self.preferences.enabled ? .repliesDisabled : .preferencesDisabled)
          self.abandonNarration()
        }
        if !self.preferences.showReplies {
          self.clearGuidanceExplanation()
        }
        self.renderNow()
        self.wake()
      }
    }.store(in: &subscriptions)
    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.pen = nil
          self.endSceneNodeVisit(reason: .displayChanged)
          if self.guidanceExplanationEvidence != nil { self.clearGuidanceExplanation() }
          self.guidance = nil
          self.preview = nil
          self.lastPlacement = nil
          self.initialized = false
          self.pointerMoved(to: self.observesPointer ? NSEvent.mouseLocation : self.pointer)
          self.renderNow()
        }
      }.store(in: &subscriptions)
    // The display clock sleeps during a completed caption's reading hold.
    // App activation must therefore invalidate screen-bound text independently.
    NSWorkspace.shared.notificationCenter.publisher(
      for: NSWorkspace.didActivateApplicationNotification
    )
    .sink { [weak self] _ in
      Task { @MainActor [weak self] in self?.syncModel() }
    }.store(in: &subscriptions)
    for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
    {
      NSWorkspace.shared.notificationCenter.publisher(for: name).sink { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.suspended = true
          self.clearPresentation(reason: .suspended)
          self.hidePanel()
        }
      }.store(in: &subscriptions)
    }
    for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
      NSWorkspace.shared.notificationCenter.publisher(for: name).sink { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.suspended = false
          self.pointerMoved(to: NSEvent.mouseLocation)
        }
      }.store(in: &subscriptions)
    }
    if observePointer {
      let mask: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
      ]
      globalMouse = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
        MainActor.assumeIsolated { self?.pointerMoved(to: NSEvent.mouseLocation) }
      }
      localMouse = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
        MainActor.assumeIsolated { self?.pointerMoved(to: NSEvent.mouseLocation) }
        return event
      }
    }
    pointerMoved(to: pointer)
  }

  var snapshot: CursorCompanionSnapshot {
    let sorted = intervals.sorted()
    return CursorCompanionSnapshot(
      generation: generation, phase: phase.rawValue, text: visibleText,
      frame: panel.frame, bodyCenter: lastBodyCenter, visible: mounted,
      ignoresMouseEvents: panel.ignoresMouseEvents, canBecomeKey: panel.canBecomeKey,
      following: guidance == nil && preview == nil && sceneVisit == nil && pen == nil,
      displayLinkRunning: link != nil || fixtureClock != nil,
      callbacks: intervals.count,
      p95CallbackIntervalMS: sorted.isEmpty
        ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)] * 1_000,
      timing: timing)
  }

  func beginInput(generation: UInt64) {
    guard generation >= watermark else { return }
    begin(generation: generation, stage: .input, phase: .preparing)
  }

  func beginResponse(generation: UInt64, isGuidance: Bool = false) {
    guard generation >= watermark else { return }
    begin(generation: generation, stage: .response, phase: .thinking)
    self.isGuidance = isGuidance
  }

  private func begin(generation: UInt64, stage: Stage, phase: NotchActivityPhase) {
    clearPresentation(reason: stage == .input ? .newInput : .newResponse)
    watermark = generation
    self.generation = generation
    self.stage = stage
    self.phase = phase
    workspace?.setCursorReplyVisible(keepsReply && preferences.enabled)
    if workspace != nil, !mounted {
      let target = followTarget
      let dock = exclusionFrames().first
      let origin = reduceMotion ? target : dock.map { CGPoint(x: $0.midX, y: $0.minY) } ?? target
      x = NotchSpring(origin.x, frequency: 21)
      y = NotchSpring(origin.y, frequency: 21)
      x.target = target.x
      y.target = target.y
      initialized = true
    }
    beganAt = ProcessInfo.processInfo.systemUptime
    // Reset layers synchronously: a new hold never inherits response dots/text.
    view.reset()
    renderNow()
    wake()
  }

  private func returnToDock() {
    guard stage == .response, let owner = generation else { return }
    // Reject delayed starts as well as queued preview/narration updates.
    // The next real input has its own generation.
    watermark = max(watermark, owner &+ 1)
    clearPresentation(reason: .presentationCleared)
    hidePanel()
    guard let model, owner == model.taskGeneration, model.automaticTaskStatus == nil,
      model.busy || model.presentingExplanation || model.voice.hasPendingSpeech
        || model.presentingGuidance || model.guidanceRuntime.isActive
    else { return }
    model.stop()
  }

  func cancel(generation: UInt64) {
    guard generation >= watermark else { return }
    watermark = generation
    clearPresentation(reason: .generationCancelled)
    renderNow()
    wake()
  }

  /// Keep the owned flight/caption clocks, but never paint old screen-bound
  /// geometry while its target is undergoing native visual corroboration.
  func setGuidanceVisibilitySuspended(_ value: Bool) {
    guidanceVisibilitySuspended = value && isGuidance
    panel.alphaValue = guidanceVisibilitySuspended ? 0 : 1
    if !guidanceVisibilitySuspended {
      renderNow()
      wake()
    }
  }

  @discardableResult func accept(_ preview: ProviderTextPreview, generation: UInt64) -> Bool {
    guard narration == nil, self.generation == generation, stage == .response, !isGuidance,
      preferences.enabled,
      preferences.showReplies
    else { return true }
    let accepted = reveal.append(
      unitID: preview.unitID, text: preview.text, isComplete: preview.isComplete)
    if !accepted, reveal.pendingUnitCount == CursorTextReveal.maximumPendingUnits,
      preview.unitID > (highestAcceptedPreviewID ?? -1),
      preview.text.utf8.count <= CursorTextReveal.maximumUnitUTF8Bytes
    {
      return false
    }
    guard accepted else {
      model?.record("cursor.preview.rejectedOrBackpressured")
      return true
    }
    highestAcceptedPreviewID = max(highestAcceptedPreviewID ?? -1, preview.unitID)
    let elapsed = (ProcessInfo.processInfo.systemUptime - beganAt) * 1_000
    if timing.firstPreviewMS == nil && !preview.text.isEmpty { timing.firstPreviewMS = elapsed }
    if timing.firstCompleteTextMS == nil && preview.isComplete {
      timing.firstCompleteTextMS = elapsed
    }
    cancelDismissal()
    view.cancelCaptionDismissal()
    wake()
    return true
  }

  /// The caller starts this lease before enqueuing native speech. An empty
  /// native caption remains owned until a real range or explicit finish arrives.
  @discardableResult func beginNarration(
    text: String, context: VoiceNarrationContext, nativeSpeech: Bool
  ) -> Bool {
    beginCaption(text: text, context: context, nativeSpeech: nativeSpeech, guidanceCaption: false)
  }

  @discardableResult func beginGuidanceNarration(
    text: String, context: VoiceNarrationContext, nativeSpeech: Bool
  ) -> Bool {
    guard let evidence = model?.evidence, generation == context.generation,
      model?.taskGeneration == context.generation
    else { return false }
    let source = guidance?.evidence ?? ScreenEvidenceIdentity(evidence)
    guard source.matches(evidence) else { return false }
    if !nativeSpeech, let visibleLabel = guidance?.fullyVisibleLabel,
      visibleLabel == text.trimmingCharacters(in: .whitespacesAndNewlines)
    {
      clearGuidanceExplanation()
      return false
    }
    let accepted = beginCaption(
      text: text, context: context, nativeSpeech: nativeSpeech,
      guidanceCaption: true)
    if accepted {
      guidanceExplanationEvidence = source
      showingGuidanceExplanation = true
      guidanceCaptionActive = true
    }
    return accepted
  }

  private func beginCaption(
    text: String, context: VoiceNarrationContext, nativeSpeech: Bool, guidanceCaption: Bool
  ) -> Bool {
    guard preferences.enabled, preferences.showReplies, !suspended,
      generation == context.generation, model?.taskGeneration == context.generation,
      stage == .response, isGuidance == guidanceCaption,
      let next = CursorNarrationCaption(text: text, context: context, nativeSpeech: nativeSpeech)
    else { return false }
    if let narration, narration.context == context, narration.text == text,
      narration.nativeSpeech == nativeSpeech
    {
      return true
    }
    if let visit = sceneVisit,
      visit.authority.generation != context.generation
        || visit.authority.beatID != context.narrationID
    {
      endSceneNodeVisit(reason: .narrationContextChanged)
    }
    abandonNarration()
    narration = next
    guidanceCaptionActive = guidanceCaption
    if guidanceCaption { showingGuidanceExplanation = true }
    reveal.reset()
    highestAcceptedPreviewID = nil
    word = nil
    visibleText = ""
    cancelDismissal()
    view.reset()
    phase = .thinking
    renderNow()
    wake()
    return true
  }

  func updateNarration(_ update: VoiceUtteranceUpdate) {
    guard generation == update.context.generation,
      model?.taskGeneration == update.context.generation,
      var owned = narration, owned.context == update.context, owned.nativeSpeech
    else { return }
    let previous = owned.visibleText
    let changed = owned.receive(update)
    narration = owned
    if owned.cancelled {
      // The owner may now explicitly restart the same text in local mode.
      abandonNarration()
      renderNow()
      wake()
      return
    }
    guard changed else { return }
    word = nextWord(previous: previous, current: owned.visibleText)
    phase = .speaking
    cancelDismissal()
    view.cancelCaptionDismissal()
    renderNow()
    wake()
  }

  func finishNarration(context: VoiceNarrationContext) {
    guard generation == context.generation, model?.taskGeneration == context.generation,
      let owned = narration, owned.context == context, owned.nativeSpeech
    else { return }
    if owned.visibleText != owned.text {
      word = nextWord(previous: owned.visibleText, current: owned.text)
    }
    endSceneNodeVisit(for: context, reason: .nativeNarrationFinished)
    narration = nil
    settleNarrationText(owned.text)
    renderNow()
    finishIfReady()
    wake()
  }

  private func settleNarrationText(_ text: String) {
    reveal.reset()
    _ = reveal.append(unitID: 0, text: text, isComplete: true)
    _ = reveal.fastForward()
    highestAcceptedPreviewID = 0
  }

  private func dispatchNarrationCompletion(_ context: VoiceNarrationContext) {
    // The callback may synchronously begin another stage. Deliver only after
    // the current state transition/render submission has completely returned.
    Task { @MainActor [weak self] in self?.onNarrationCaptionCompleted?(context) }
  }

  private func abandonNarration() {
    guard var owned = narration else { return }
    endSceneNodeVisit(for: owned.context, reason: .narrationAbandoned)
    narration = nil
    reveal.reset()
    highestAcceptedPreviewID = nil
    word = nil
    visibleText = ""
    view.reset()
    if let context = owned.takeLocalCompletion(at: 0, force: true) {
      dispatchNarrationCompletion(context)
    }
  }

  private func completeLocalNarrationAfterSubmission(at uptime: TimeInterval) {
    guard var owned = narration else { return }
    owned.didSubmitCaption(at: uptime, reduceMotion: reduceMotion)
    if owned.needsLocalCompletionTick, !guidanceCaptionActive,
      model?.holdLessonCompletion(owned.context, at: uptime, writing: pen?.tip != nil) == true
    {
      narration = owned
      return
    }
    let context = owned.takeLocalCompletion(at: uptime)
    narration = owned
    guard let context else { return }
    endSceneNodeVisit(for: context, reason: .localCaptionCompleted)
    narration = nil
    settleNarrationText(owned.text)
    dispatchNarrationCompletion(context)
  }

  /// The overlay revokes the old projection before resolving the next one.
  /// Carry only motion across that gap. A new point still needs fresh authority.
  func prepareSceneTransition(context: VoiceNarrationContext, focusID: String?) {
    handoff = nil
    guard let focusID, let previous = sceneVisit?.authority, !reduceMotion,
      previous.generation == context.generation, previous.beatID == context.narrationID,
      previous.focusID != focusID
    else { return }
    handoff = Handoff(
      context: context, focusID: focusID, velocity: lastBodyVelocity,
      began: ProcessInfo.processInfo.systemUptime)
  }

  /// A generated explanation uses its admitted document/presentation lease;
  /// this path has no screen-capture evidence or desktop automation authority.
  @discardableResult func visitSceneNode(
    authority: SceneFocusAuthority, point: CGPoint
  ) -> Bool {
    let validation = sceneBoundsValidation(for: authority)
    guard let bounds = validation.bounds,
      SceneCursorVisit.valid(point: point, in: bounds)
    else {
      if sceneVisit?.authority == authority {
        cancelSceneNodeVisit(
          authority: authority, reason: validation.failure ?? .pointOrBoundsInvalid)
      }
      return false
    }
    if sceneVisit?.authority == authority {
      return updateSceneNodeVisit(authority: authority, point: point)
    }
    let now = ProcessInfo.processInfo.systemUptime
    let body = hasRenderedBody ? lastBodyCenter : CGPoint(x: x.value, y: y.value)
    let offset = heading.sceneCenterOffset
    var velocity = lastBodyVelocity
    if let handoff, handoff.context.generation == authority.generation,
      handoff.context.narrationID == authority.beatID, handoff.focusID == authority.focusID,
      now < handoff.began + 0.12
    {
      let carry = exp(-32 * (now - handoff.began))
      velocity = CGPoint(x: handoff.velocity.x * carry, y: handoff.velocity.y * carry)
    }
    handoff = nil
    guard
      let next = SceneCursorVisit(
        authority: authority,
        from: CGPoint(x: body.x - offset.x, y: body.y - offset.y),
        point: point, bounds: bounds, at: now,
        initialVelocity: reduceMotion || !hasRenderedBody ? .zero : CGPoint(
          x: velocity.x - heading.sceneCenterVelocity.x,
          y: velocity.y - heading.sceneCenterVelocity.y))
    else { return false }
    let replaced = sceneVisit?.authority
    resumeAfterBeat = 0
    sceneVisit = next
    if !reduceMotion { model?.protectTeachingLanding(authority, until: next.firstLandingDeadline) }
    if let replaced { reportSceneNodeVisitEnded(replaced, reason: .replacedByNewVisit) }
    guard sceneVisit?.authority == authority else { return false }
    cancelDismissal()
    view.cancelCaptionDismissal()
    renderNow()
    wake()
    return sceneVisit?.authority == authority
  }

  @discardableResult func updateSceneNodeVisit(
    authority: SceneFocusAuthority, point: CGPoint
  ) -> Bool {
    guard sceneVisit?.authority == authority else { return false }
    let validation = sceneBoundsValidation(for: authority)
    guard let bounds = validation.bounds,
      sceneVisit?.authority == authority,
      sceneVisit?.update(
        authority: authority, point: point, bounds: bounds,
        at: ProcessInfo.processInfo.systemUptime, reduceMotion: reduceMotion) == true
    else {
      cancelSceneNodeVisit(
        authority: authority, reason: validation.failure ?? .projectionUpdateRejected)
      return false
    }
    renderNow()
    wake()
    return sceneVisit?.authority == authority
  }

  func cancelSceneNodeVisit(authority: SceneFocusAuthority? = nil) {
    cancelSceneNodeVisit(
      authority: authority,
      reason: authority == nil ? .explicitCancellation : .explicitScopedCancellation)
  }

  private func cancelSceneNodeVisit(
    authority: SceneFocusAuthority?, reason: SceneCursorVisitEndReason
  ) {
    guard let current = sceneVisit, authority == nil || current.authority == authority else {
      return
    }
    endSceneNodeVisit(reason: reason)
    renderNow()
    wake()
  }

  private func currentSceneBounds(for authority: SceneFocusAuthority) -> CGRect? {
    sceneBoundsValidation(for: authority).bounds
  }

  private func sceneBoundsValidation(
    for authority: SceneFocusAuthority
  ) -> (bounds: CGRect?, failure: SceneCursorVisitEndReason?) {
    guard ownsSceneAuthority(authority) else { return (nil, .authorityUnavailable) }
    guard let observer = sceneNodeVisitBounds else { return (nil, .boundsObserverUnavailable) }
    guard let bounds = observer(authority) else { return (nil, .hostBoundsUnavailable) }
    guard ownsSceneAuthority(authority) else { return (nil, .authorityChangedDuringBoundsRead) }
    return (bounds, nil)
  }

  private func ownsSceneAuthority(_ authority: SceneFocusAuthority) -> Bool {
    guard preferences.enabled, preferences.showReplies, !suspended,
      stage == .response, !isGuidance, guidance == nil,
      generation == authority.generation, let model,
      model.taskGeneration == authority.generation,
      let document = model.explanationDisplayDocument
    else { return false }
    return authority.matches(document: document)
  }

  private func validateSceneNodeVisit() {
    guard let current = sceneVisit else { return }
    let validation = sceneBoundsValidation(for: current.authority)
    // The host callback may synchronously publish a newer presentation.
    guard sceneVisit?.authority == current.authority else { return }
    guard let bounds = validation.bounds else {
      endSceneNodeVisit(reason: validation.failure ?? .hostBoundsUnavailable)
      return
    }
    guard SceneCursorVisit.valid(point: current.target, in: bounds) else {
      endSceneNodeVisit(reason: .pointOrBoundsInvalid)
      return
    }
    guard !exclusionFrames().contains(where: { $0.contains(current.target) }) else {
      endSceneNodeVisit(reason: .pointExcluded)
      return
    }
  }

  private func endSceneNodeVisit(
    for context: VoiceNarrationContext, reason: SceneCursorVisitEndReason
  ) {
    guard let current = sceneVisit, current.authority.generation == context.generation,
      current.authority.beatID == context.narrationID
    else { return }
    endSceneNodeVisit(reason: reason)
  }

  private func endSceneNodeVisit(reason: SceneCursorVisitEndReason) {
    guard let previous = sceneVisit else { return }
    sceneVisit = nil
    resumeFollower()
    if let handoff, reason == .explicitScopedCancellation,
      handoff.context.generation == previous.authority.generation,
      handoff.context.narrationID == previous.authority.beatID
    {
      resumeAfterBeat = handoff.began + 0.12
    } else if !reduceMotion && (reason == .nativeNarrationFinished || reason == .localCaptionCompleted) {
      resumeAfterBeat = ProcessInfo.processInfo.systemUptime + 0.32
      awaitingTeachingStep = true
    }
    reportSceneNodeVisitEnded(previous.authority, reason: reason)
  }

  private func reportSceneNodeVisitEnded(
    _ authority: SceneFocusAuthority, reason: SceneCursorVisitEndReason
  ) {
    lastSceneNodeVisitEndReason = reason
    onSceneNodeVisitEnded?(authority, reason)
  }

  private func previewGuidance(generation: UInt64, bounds: CGRect?) {
    guard generation == self.generation else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard let bounds, isGuidance, stage == .response, guidance == nil, narration == nil,
      preferences.enabled, !suspended, model?.busy == true, model?.taskGeneration == generation,
      let evidence = model?.evidence, evidence.foregroundPID == guidanceForegroundPID(),
      now >= evidence.capturedAt, now - evidence.capturedAt < ScreenGuidancePolicy.admissionEvidenceAge,
      let motion = GuidancePreviewMotion(
        target: bounds, display: evidence.screenRect, start: lastBodyCenter,
        velocity: reduceMotion || lastBodyVelocity == .zero ? nil : lastBodyVelocity)
    else {
      guard preview != nil else { return }
      // The painted glyph is already neutral. If a confirmed mark follows
      // in this callback, start there without submitting a clamped mouse pose.
      releasePreview()
      wake()
      return
    }
    let identity = ScreenEvidenceIdentity(evidence)
    if preview?.motion.target == bounds, preview?.evidence == identity { return }
    preview = Preview(
      motion: motion, evidence: identity, began: now,
      expires: evidence.capturedAt + ScreenGuidancePolicy.admissionEvidenceAge)
    renderNow()
    wake()
  }

  private func releasePreview() {
    preview = nil
    resumeFollower(fromGuidance: true)
  }

  private func validatePreview(at now: TimeInterval) {
    guard let preview else { return }
    guard now < preview.expires, generation == model?.taskGeneration, model?.busy == true,
      preview.evidence.matches(model?.evidence),
      guidanceForegroundPID() == preview.evidence.foregroundPID
    else {
      releasePreview()
      return
    }
  }

  /// Called only after OverlayHost accepted the target against the selected
  /// evidence. Guidance has a separate lifetime from pointer-following.
  @discardableResult func guide(
    target: ProviderTarget, evidence: ScreenEvidence, generation: UInt64,
    annotationLayout: GuidanceAnnotationLayout? = nil
  ) -> TimeInterval {
    guard preferences.enabled, !suspended, self.generation == generation, stage == .response,
      evidence.screenRect.width > 0, evidence.screenRect.height > 0,
      target.instruction.utf8.count <= 32_000
    else { return 0 }
    let now = ProcessInfo.processInfo.systemUptime
    guard now >= evidence.capturedAt,
      now - evidence.capturedAt < ScreenGuidancePolicy.admissionEvidenceAge
    else { return 0 }
    pen = nil
    endSceneNodeVisit(reason: .screenGuidanceStarted)
    if guidanceExplanationEvidence != nil {
      clearGuidanceExplanation()
    }
    let display = evidence.screenRect
    let rect = annotationLayout?.target ?? CGRect(
      x: target.x * display.width, y: target.y * display.height,
      width: target.width * display.width, height: target.height * display.height)
    let labelFrame =
      annotationLayout.map {
        GuidanceAnnotationLayout.globalLabelFrame($0, display: display)
      } ?? GuidanceAnnotationLayout.labelFrame(target: target, display: display)
    let label = GuidanceAnnotationLayout.labelText(target: target)
    let offset = CursorCompanionGlyph.tipOffset.applying(
      CGAffineTransform(rotationAngle: heading.radians))
    // The next path animates the nib. Convert painted body velocity to nib
    // velocity once, including rotation during a mid-flight correction.
    let angular = heading.sceneCenterVelocity
    let velocity = CGPoint(x: lastBodyVelocity.x - angular.x, y: lastBodyVelocity.y - angular.y)
    preview = nil
    let motion = GuidancePointerMotion(
      display: display, rect: rect, shape: target.shape, label: labelFrame,
      start: CGPoint(x: lastBodyCenter.x + offset.x, y: lastBodyCenter.y - offset.y),
      velocity: reduceMotion || velocity == .zero ? nil : velocity)
    let labelFits = !labelFrame.isEmpty
      && GuidanceAnnotationLayout.labelSize(text: label).width <= labelFrame.width
    guidance = Guidance(
      motion: motion, began: now,
      expires: now + (reduceMotion ? 0 : motion.duration) + 0.65,
      evidence: ScreenEvidenceIdentity(evidence),
      labelFrame: labelFrame,
      fullyVisibleLabel: labelFits ? label.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
      explanatory: target.advanceOn == "manual" && target.awaitUser != true)
    // A short attached label is not a substitute for the full screen answer.
    // Keep the explanation available while pointing and on return to the mouse.
    if target.advanceOn == "manual",
      target.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        != target.label?.trimmingCharacters(in: .whitespacesAndNewlines),
      !target.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      let id = (highestAcceptedPreviewID ?? -1) + 1
      if reveal.append(unitID: id, text: target.instruction, isComplete: true) {
        highestAcceptedPreviewID = id
        showingGuidanceExplanation = true
        guidanceExplanationEvidence = ScreenEvidenceIdentity(evidence)
      }
    }
    cancelDismissal()
    view.cancelCaptionDismissal()
    model?.record("cursor.guidance.flightStarted")
    wake()
    return reduceMotion ? 0 : motion.approach.duration
  }

  func pointerMoved(to point: CGPoint) {
    guard point.x.isFinite, point.y.isFinite else { return }
    pointer = point
    // Remember the latest mouse location for the next question without
    // submitting hidden window updates on every idle mouse event.
    if workspace != nil, stage == nil { return }
    handoff = nil
    resumeAfterBeat = 0
    let target = followTarget
    if !initialized || reduceMotion {
      x = NotchSpring(target.x, frequency: 38)
      y = NotchSpring(target.y, frequency: 38)
      initialized = true
    }
    x.target = target.x
    y.target = target.y
    // During an answer the pointer can stay in the dashboard while the pen
    // writes elsewhere. Never tear down that flight on notch entry.
    if !keepsReply, sceneVisit == nil, pen?.tip == nil,
      exclusionFrames().contains(where: { $0.contains(pointer) })
    {
      hidePanel()
    }
    // NSView's display link does not tick an offscreen window. Mount the first
    // pose (or returning follower) before asking the clock to animate it.
    if !mounted { renderNow() }
    wake()
  }

  private var followTarget: CGPoint {
    if keepsReply, let dock = exclusionFrames().first(where: { $0.contains(pointer) }) {
      // Keep typing and narration alive when the mouse stays in the notch.
      // A tall dashboard needs a side landing so the bubble has headroom.
      if dock.height > 120 {
        return CGPoint(x: dock.maxX + 42, y: dock.midY)
      }
      let clearBottom = workspace?.clearFrame?.minY ?? dock.minY
      return CGPoint(x: dock.midX, y: min(dock.minY, clearBottom) - 48)
    }
    return CGPoint(x: pointer.x + 17, y: pointer.y - 22)
  }
  private var reduceMotion: Bool {
    syntheticReduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }

  private func scheduleModelUpdate() {
    guard !scheduledUpdate else { return }
    scheduledUpdate = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.scheduledUpdate = false
      self.syncModel()
    }
  }

  private func syncModel() {
    guard let model, let generation, generation == model.taskGeneration else { return }
    validateGuidanceExplanation()
    if model.error != nil && model.cursorFailureGeneration != generation {
      cancel(generation: generation)
      return
    }
    switch stage {
    case .input:
      switch model.voiceInputState {
      case "Preparing microphone": phase = .preparing
      case "Listening": phase = .listening
      case "Release Control+Option to send": phase = .awaitingRelease
      case "Finishing speech": phase = .thinking
      default:
        if !model.listening && !model.pushToTalkActive {
          clearPresentation(reason: .inputEnded)
        }
      }
    case .response:
      phase =
        model.state == "Speaking" && model.voice.hasPendingSpeech
        ? .speaking
        : (model.busy || model.voice.hasPendingSpeech || model.presentingExplanation
          ? .thinking : .idle)
      finishIfReady()
    case nil: break
    }
    renderNow()
    wake()
  }

  private func finishIfReady() {
    guard stage == .response, let model, !model.busy, !model.voice.hasPendingSpeech,
      !model.presentingExplanation, narration == nil,
      !reveal.hasPending, guidance == nil, sceneVisit == nil, pen == nil, dismissal == nil
    else { return }
    phase = .idle
    // The display link still sleeps once motion and word reveal settle.
    // Keep the final painted caption until Clear or a replacement turn.
    if keepsReply { return }
    if reveal.visibleText.isEmpty {
      clearPresentation(reason: .responseCompleted)
    } else {
      let deadline = ProcessInfo.processInfo.systemUptime + 3.5
      dismissal = deadline
      let owner = generation
      dismissalTask = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .milliseconds(3_500)) } catch { return }
        guard let self, self.generation == owner, self.dismissal == deadline else { return }
        self.view.dismissCaption(animated: !self.reduceMotion)
        if !self.reduceMotion {
          do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        }
        guard self.generation == owner, self.dismissal == deadline else { return }
        self.dismissalTask = nil
        self.clearPresentation(reason: .captionDismissed)
        self.renderNow()
        self.wake()
      }
    }
  }

  private func clearPresentation(reason: SceneCursorVisitEndReason) {
    pen = nil
    endSceneNodeVisit(reason: reason)
    resumeAfterBeat = 0
    handoff = nil
    abandonNarration()
    if guidance != nil || preview != nil {
      preview = nil
      resumeFollower(fromGuidance: true)
    }
    generation = nil
    stage = nil
    workspace?.setCursorReplyVisible(false)
    isGuidance = false
    guidanceVisibilitySuspended = false
    showingGuidanceExplanation = false
    guidanceCaptionActive = false
    guidanceExplanationEvidence = nil
    phase = .idle
    reveal.reset()
    highestAcceptedPreviewID = nil
    visibleText = ""
    firstGlyphRecorded = false
    word = nil
    timing = CursorCompanionTiming()
    guidance = nil
    cancelDismissal()
    view.reset()
  }

  private func wake() {
    guard preferences.enabled, !suspended else {
      hidePanel()
      return
    }
    guard mounted else { return }
    if fixtureDisplay != nil {
      guard fixtureClock == nil else { return }
      lastTick = ProcessInfo.processInfo.systemUptime
      fixtureClock = Task { @MainActor [weak self] in
        while !Task.isCancelled, self != nil {
          do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
          self?.advanceFrame()
        }
      }
      return
    }
    if link == nil {
      lastTick = ProcessInfo.processInfo.systemUptime
      let clock = view.displayLink(target: self, selector: #selector(tick(_:)))
      clock.add(to: .main, forMode: .common)
      link = clock
    }
  }

  private func validateGuidanceFlight(at now: TimeInterval) {
    guard let guidance else { return }
    guard generation == model?.taskGeneration, guidance.evidence.matches(model?.evidence),
      guidanceForegroundPID() == guidance.evidence.foregroundPID,
      now >= guidance.began, now - guidance.began < ScreenGuidancePolicy.markedTargetLifetime,
      // The provider queue may already hold the next tour stop when this
      // caption finishes. Keep pointing until it arrives or the turn ends.
      now < guidance.expires || (guidanceCaptionActive && narration != nil)
        || (guidance.explanatory && model?.busy == true)
    else {
      self.guidance = nil
      resumeFollower(fromGuidance: true)
      model?.record("cursor.guidance.invalidated")
      return
    }
  }

  @objc private func tick(_ sender: CADisplayLink) {
    advanceFrame()
  }

  private func advanceFrame() {
    let now = ProcessInfo.processInfo.systemUptime
    let elapsed = max(0, now - lastTick)
    if intervals.count < 2_400 { intervals.append(elapsed) }
    lastTick = now
    validateGuidanceExplanation()
    validateGuidanceFlight(at: now)
    validateSceneNodeVisit()
    if guidance == nil && preview == nil && sceneVisit == nil && !holdingBetweenSteps
      && (reduceMotion || now >= resumeAfterBeat)
    {
      resumeAfterBeat = 0
      let target = followTarget
      if reduceMotion {
        x = NotchSpring(target.x, frequency: 38)
        y = NotchSpring(target.y, frequency: 38)
      } else {
        x.target = target.x
        y.target = target.y
        x.advance(by: min(elapsed, 0.1))
        y.advance(by: min(elapsed, 0.1))
        if x.frequency != 38, x.isSettled, y.isSettled {
          x = NotchSpring(target.x, frequency: 38)
          y = NotchSpring(target.y, frequency: 38)
        }
      }
    }
    // Native ranges follow speech. Silent captions advance the same pointing
    // sequence from the words actually revealed by the local clock.
    let approaching = guidance.map { now < $0.began + $0.motion.approach.duration } ?? false
    if !approaching || reduceMotion {
      if var owned = narration {
        let previous = owned.visibleText
        let advanced = owned.advance(by: min(elapsed, 0.1), reduceMotion: reduceMotion)
        if advanced {
          word = nextWord(previous: previous, current: owned.visibleText)
        }
        narration = owned
        // Publish after storing the caption. A focus change can synchronously
        // render, replace the current visit or cancel this response.
        if advanced, !isGuidance, !owned.nativeSpeech, owned.visibleText != previous {
          onNarrationReveal?(owned.context, owned.visibleText.utf16.count)
        }
      } else {
        let previous = reveal.visibleText
        let previousID = reveal.currentUnitID
        if reveal.advance(by: min(elapsed, 0.1), reduceMotion: reduceMotion) {
          word = nextWord(previous: previous, previousID: previousID, reveal: reveal)
        }
      }
    }
    finishIfReady()
    renderNow(headingElapsed: min(elapsed, 0.1))
    completeLocalNarrationAfterSubmission(at: ProcessInfo.processInfo.systemUptime)
    if pen == nil && guidance == nil && preview == nil && sceneVisit == nil
      && (holdingBetweenSteps || (x.isSettled && y.isSettled))
      && heading.isSettled
      && !(narration?.hasRevealableText ?? reveal.hasRevealableText)
      && narration?.needsLocalCompletionTick != true
    {
      stopClock()
    }
  }

  private func renderNow(headingElapsed: TimeInterval = 0) {
    validateGuidanceExplanation()
    validateSceneNodeVisit()
    guard preferences.enabled, !suspended else {
      endSceneNodeVisit(reason: suspended ? .suspended : .preferencesDisabled)
      abandonNarration()
      hidePanel()
      return
    }
    if workspace != nil, stage == nil {
      hidePanel()
      return
    }
    if generation != model?.taskGeneration || !preferences.showReplies { pen = nil }
    let visibilityPoint = pen?.tip ?? sceneVisit?.target ?? pointer
    guard keepsReply || !exclusionFrames().contains(where: { $0.contains(visibilityPoint) }) else {
      // A hidden view has no display-link callbacks to finish local pacing.
      // Local fallback releases its gate; real speech retains its owned caption
      // until its native callback, even if the pointer is parked in the notch.
      if narration?.nativeSpeech != true { abandonNarration() }
      hidePanel()
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    // The clock sleeps while the notch conceals the pointer. Recheck a former
    // flight before the first visible layer submission on the way back out.
    if !mounted || headingElapsed == 0 { validateGuidanceFlight(at: now) }
    validatePreview(at: now)
    var center = CGPoint(x: x.value, y: y.value)
    var rotation: CGFloat = 0
    var emphasis: SceneCursorVisit.Emphasis?
    var text =
      preferences.showReplies && (!isGuidance || showingGuidanceExplanation)
      ? (narration?.visibleText ?? reveal.visibleText) : ""
    if let visit = sceneVisit, let pose = visit.pose(at: now, reduceMotion: reduceMotion) {
      center = pose.point
      emphasis = visit.emphasis(at: now, reduceMotion: reduceMotion)
      rotation = emphasis?.tilt ?? atan2(-pose.tangent.y, pose.tangent.x)
    }
    if let preview {
      let flight = preview.motion.flight
      center = reduceMotion ? flight.end : flight.point(at: (now - preview.began) / flight.duration)
      text = ""
    }
    let pointing = guidance.map { $0.motion.pose(elapsed: now - $0.began, reduced: reduceMotion) }
    if let pointing {
      center = pointing.tip
      rotation = pointing.angle
      emphasis = pointing.contact
      if !guidanceCaptionActive { text = "" }
    }
    // Angle the nib up and left. The body sits in the blank space after
    // the current glyph, with its actual rotated tip on the baseline.
    if pen?.tip != nil { rotation = -2.35 }
    heading.update(toward: rotation, elapsed: headingElapsed, reduceMotion: reduceMotion)
    if sceneVisit != nil {
      let offset = heading.sceneCenterOffset
      center = CGPoint(x: center.x + offset.x, y: center.y + offset.y)
    }
    let drawnRotation = reduceMotion && (pen?.tip != nil || pointing != nil) ? rotation : heading.radians
    if pointing != nil {
      let offset = CursorCompanionGlyph.tipOffset.applying(CGAffineTransform(rotationAngle: drawnRotation))
      center.x -= offset.x
      center.y += offset.y
    }
    if var pen {
      let t = pen.progress(at: now, reduced: reduceMotion)
      if let tip = pen.sample(elapsed: headingElapsed, reduced: reduceMotion) {
        let offset = CursorCompanionGlyph.tipOffset.applying(
          CGAffineTransform(rotationAngle: drawnRotation))
        center = CGPoint(x: tip.x - offset.x, y: tip.y + offset.y)
      }
      if t < 1 {
        let origin = pen.origin
        center = CGPoint(
          x: origin.x + (center.x - origin.x) * t,
          y: origin.y + (center.y - origin.y) * t)
      }
      if pen.tip == nil && t == 1 {
        self.pen = nil
        scheduleModelUpdate()
      } else {
        self.pen = pen
        emphasis = nil
      }
    }
    // The full reply remains in Chat. A rolling caption bounds layout work and
    // keeps long answers beside the pointer rather than covering the display.
    visibleText = Self.captionWindow(text)
    let display: CGRect
    let visibleFrame: CGRect
    if let fixtureDisplay {
      display = fixtureDisplay
      visibleFrame = fixtureDisplay
    } else if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
      ?? NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main
    {
      display = screen.frame
      visibleFrame = screen.visibleFrame
    } else {
      hidePanel()
      return
    }
    let owner = sceneVisit?.authority
    let sceneBounds = owner.flatMap { currentSceneBounds(for: $0) }
    // The bounds callback can re-enter and submit a replacement visit.
    guard sceneVisit?.authority == owner else { return }
    if owner != nil, sceneBounds == nil {
      endSceneNodeVisit(reason: .hostBoundsUnavailable)
      renderNow()
      return
    }
    var placement = CursorCompanionLayout.placement(
      anchor: center, bubbleSize: view.measure(text: visibleText, maxWidth: 300),
      display: display, visible: visibleFrame, previous: lastPlacement,
      sceneTarget: sceneVisit?.target, sceneBounds: sceneBounds)
    if sceneVisit != nil || pen != nil || guidance != nil || preview != nil {
      placement = SceneCursorVisit.anchoring(placement, bodyCenter: center)
    }
    if let guidance, !visibleText.isEmpty {
      placement = SceneCursorVisit.avoidingScene(
        placement, bounds: guidance.motion.target, display: display, visible: visibleFrame,
        boards: [guidance.motion.target, guidance.labelFrame].filter { !$0.isEmpty })
    } else if !visibleText.isEmpty, !isGuidance {
      var obstacles = lessonBoardFrames()
      if keepsReply, pen == nil {
        obstacles += exclusionFrames()
        if let clear = workspace?.clearFrame { obstacles.append(clear) }
      }
      placement = SceneCursorVisit.avoidingScene(
        placement, bounds: sceneBounds ?? .zero, display: display, visible: visibleFrame,
        boards: obstacles, writing: pen != nil)
    }
    if lastRequestedWindowFrame != placement.frame || lastPlacement?.frame != panel.frame {
      panel.setFrame(placement.frame, display: false)
      lastRequestedWindowFrame = placement.frame
    }
    // The window server may round the requested fractional origin/size. Use
    // its accepted frame before submitting view-local layers, so the glyph
    // tip and caption keep their intended global logical-point coordinates.
    placement = CursorCompanionLayout.rebased(placement, windowFrame: panel.frame)
    lastPlacement = placement
    let acceptedViewFrame = CGRect(origin: .zero, size: panel.frame.size)
    if view.frame != acceptedViewFrame { view.frame = acceptedViewFrame }
    view.update(
      phase: phase, text: visibleText, level: model?.microphoneLevel ?? 0,
      bodyPoint: placement.bodyPoint, bubbleFrame: placement.bubbleFrame,
      rotation: drawnRotation, reduceMotion: reduceMotion,
      word: guidance == nil || guidanceCaptionActive ? word : nil, emphasis: emphasis)
    lastBodyCenter = CGPoint(
      x: placement.frame.minX + placement.bodyPoint.x,
      y: placement.frame.maxY - placement.bodyPoint.y)
    lastBodyVelocity = motionVelocity(at: now)
    if abs(lastBodyCenter.x - center.x) > 0.001 { lastBodyVelocity.x = 0 }
    if abs(lastBodyCenter.y - center.y) > 0.001 { lastBodyVelocity.y = 0 }
    hasRenderedBody = true
    panel.alphaValue = guidanceVisibilitySuspended && isGuidance ? 0 : 1
    if fixtureDisplay != nil {
      fixtureMounted = true
    } else if !panel.isVisible {
      panel.orderFrontRegardless()
    }
    if guidance == nil, !firstGlyphRecorded, !visibleText.isEmpty {
      firstGlyphRecorded = true
      timing.firstGlyphRenderSubmissionMS = (now - beganAt) * 1_000
      model?.record("cursor.firstGlyph.renderSubmitted")
    }
  }

  /// A manual answer remains tied to its source after the pointing animation
  /// ends. Natural flight expiry keeps the answer; changed evidence/apps do not.
  private func validateGuidanceExplanation() {
    guard let source = guidanceExplanationEvidence else { return }
    guard generation == model?.taskGeneration, source.matches(model?.evidence),
      guidanceForegroundPID() == source.foregroundPID
    else {
      if guidance != nil {
        guidance = nil
        resumeFollower(fromGuidance: true)
      }
      clearGuidanceExplanation()
      model?.record("cursor.guidance.explanationInvalidated")
      return
    }
  }

  private func clearGuidanceExplanation() {
    if guidanceCaptionActive {
      guidanceCaptionActive = false
      abandonNarration()
    }
    showingGuidanceExplanation = false
    guidanceExplanationEvidence = nil
    reveal.reset()
    highestAcceptedPreviewID = nil
    visibleText = ""
    word = nil
    cancelDismissal()
    view.reset()
  }

  /// Velocity of the last submitted local trajectory, in global AppKit
  /// points/second. Retargeting uses it with lastBodyCenter, never an old origin.
  private func motionVelocity(at now: TimeInterval) -> CGPoint {
    guard !reduceMotion else { return .zero }
    if let visit = sceneVisit, let pose = visit.pose(at: now) {
      let angular = heading.sceneCenterVelocity
      return CGPoint(x: pose.velocity.x + angular.x, y: pose.velocity.y + angular.y)
    }
    if let preview {
      let flight = preview.motion.flight
      return flight.velocity(at: (now - preview.began) / flight.duration)
    }
    guard let guidance else { return CGPoint(x: x.velocity, y: y.velocity) }
    let tip = guidance.motion.velocity(elapsed: now - guidance.began)
    let angular = heading.sceneCenterVelocity
    return CGPoint(x: tip.x + angular.x, y: tip.y + angular.y)
  }

  static func captionWindow(_ text: String) -> String {
    guard text.count > 220 else { return text }
    let suffix = String(text.suffix(219))
    if let boundary = suffix.firstIndex(where: { $0.isWhitespace }),
      suffix.distance(from: suffix.startIndex, to: boundary) < 32
    {
      return "…" + suffix[suffix.index(after: boundary)...]
    }
    return "…" + suffix
  }

  private func nextWord(previous: String, previousID: Int?, reveal: CursorTextReveal)
    -> CursorCaptionWord
  {
    wordSerial &+= 1
    let appended =
      previousID == reveal.currentUnitID && reveal.visibleText.hasPrefix(previous)
      ? String(reveal.visibleText.dropFirst(previous.count)) : reveal.visibleText
    return CursorCaptionWord(serial: wordSerial, suffix: appended)
  }

  private func nextWord(previous: String, current: String) -> CursorCaptionWord {
    wordSerial &+= 1
    let appended = current.hasPrefix(previous) ? String(current.dropFirst(previous.count)) : current
    return CursorCaptionWord(serial: wordSerial, suffix: appended)
  }

  func setReduceMotionForAcceptance(_ enabled: Bool?) {
    syntheticReduceMotion = enabled
    wake()
  }

  func exportSnapshot(to url: URL) async throws {
    if fixtureDisplay != nil {
      guard fixtureMounted, !panel.isVisible else {
        throw ProviderError.message("The isolated cursor must be mounted offscreen.")
      }
      try CursorCompanionAcceptance.exportRetainedLayers(view: view, to: url)
      return
    }
    guard panel.isVisible else { throw ProviderError.message("Cursor panel is hidden.") }
    let inventory = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    guard
      let window = inventory.windows.first(where: {
        $0.windowID == CGWindowID(panel.windowNumber)
          && $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
      })
    else { throw ProviderError.message("Cursor panel is unavailable for its own capture.") }
    let configuration = SCStreamConfiguration()
    configuration.width = max(1, Int(panel.frame.width * panel.backingScaleFactor))
    configuration.height = max(1, Int(panel.frame.height * panel.backingScaleFactor))
    configuration.showsCursor = false
    let image = try await SCScreenshotManager.captureImage(
      contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration
    )
    guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: url, options: .atomic)
  }

  private func stopClock() {
    fixtureClock?.cancel()
    fixtureClock = nil
    link?.invalidate()
    link = nil
  }

  private func resumeFollower(fromGuidance: Bool = false) {
    resumeAfterBeat = 0
    // A visible return starts at the submitted glyph. After an exclusion,
    // resume at the real mouse without repainting the former screen target.
    let target = followTarget
    let origin = mounted && !reduceMotion ? lastBodyCenter : target
    // Revoke the previous target immediately. Carry just the painted body
    // into a softer return, interruptible by fresh evidence on the next tick.
    let carry = fromGuidance && mounted && !reduceMotion
    let distance = hypot(target.x - origin.x, target.y - origin.y)
    let frequency = carry ? max(14, 38 - distance / 16) : 38
    let velocity = carry ? lastBodyVelocity : .zero
    let scale = min(1, 1200 / max(1, hypot(velocity.x, velocity.y)))
    x = NotchSpring(origin.x, frequency: frequency, velocity: velocity.x * scale)
    y = NotchSpring(origin.y, frequency: frequency, velocity: velocity.y * scale)
    x.target = target.x
    y.target = target.y
    initialized = true
  }

  private func hidePanel() {
    preview = nil
    pen = nil
    handoff = nil
    resumeAfterBeat = 0
    fixtureMounted = false
    heading = CursorHeading()
    initialized = false
    panel.orderOut(nil)
    stopClock()
  }

  private func cancelDismissal() {
    dismissalTask?.cancel()
    dismissalTask = nil
    dismissal = nil
  }

  func shutdown() {
    fixtureMounted = false
    stopClock()
    if let globalMouse { NSEvent.removeMonitor(globalMouse) }
    if let localMouse { NSEvent.removeMonitor(localMouse) }
    globalMouse = nil
    localMouse = nil
    subscriptions.removeAll()
    clearPresentation(reason: .shutdown)
    panel.orderOut(nil)
  }
}

private final class CursorCompanionPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
