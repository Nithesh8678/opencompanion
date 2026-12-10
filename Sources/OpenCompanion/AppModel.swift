import AppKit
import Combine
import CompanionCore
import CompanionStore
import SwiftUI

/// The host advances this binding only after a successful scene transaction.
/// Revisions are meaningful only inside the same retained document identity.
struct NotebookTurnBinding: Sendable, Equatable {
  let documentID: String?
  let revision: Int?

  func checkedBase(currentID: String?, currentRevision: Int?, proposedBase: Int?) throws -> Int {
    guard documentID == currentID, revision == currentRevision else {
      throw ProviderError.message(
        "The notebook changed while this response was being prepared. Your edits were kept; ask again to edit the current document."
      )
    }
    let base = revision ?? 0
    guard proposedBase == nil || proposedBase == base else {
      throw ProviderError.message(
        "The response used an outdated notebook revision. Your edits were kept.")
    }
    return base
  }
}

enum CapturePickerHost: Sendable, Equatable { case notch, workspace }

private enum GuidanceTurnStage: String { case prepare, capture, provider, target }

/// The actual selected-evidence payload for a turn. Manual capture provenance
/// authorizes retaining a typed attachment's scope; an automatic frame cannot
/// inherit that authority merely by remaining visible in the conversation.
struct ResponseInputPlan: Sendable {
  let requiresFreshGuidanceCapture: Bool
  let context: String
  let image: Data?
  let evidenceIdentity: ScreenEvidenceIdentity?

  static func resolve(
    policy: ResponsePolicy, voiceOnly: Bool, selectedContext: String,
    evidence: ScreenEvidence?, explicitManualEvidence: ScreenEvidenceIdentity?,
    selectedContextIsScreenDerived: Bool = false
  ) -> Self {
    if policy.route == .picture {
      return .init(requiresFreshGuidanceCapture: false, context: "", image: nil, evidenceIdentity: nil)
    }
    if !policy.permitsScreenEvidence {
      return .init(
        requiresFreshGuidanceCapture: false,
        context: voiceOnly || selectedContextIsScreenDerived ? "" : selectedContext,
        image: nil, evidenceIdentity: nil)
    }
    if policy.route == .screenGuidance {
      if !voiceOnly, let evidence, explicitManualEvidence?.matches(evidence) == true {
        return .init(
          requiresFreshGuidanceCapture: false, context: evidence.semanticText,
          image: evidence.image, evidenceIdentity: ScreenEvidenceIdentity(evidence))
      }
      return .init(
        requiresFreshGuidanceCapture: true, context: "", image: nil, evidenceIdentity: nil)
    }
    if voiceOnly {
      return .init(
        requiresFreshGuidanceCapture: false, context: "", image: nil, evidenceIdentity: nil)
    }
    let selectedFrame = evidence.flatMap { frame in
      explicitManualEvidence?.matches(frame) == true ? frame : nil
    }
    return .init(
      requiresFreshGuidanceCapture: false,
      context: selectedContext + (selectedFrame?.semanticText ?? ""), image: selectedFrame?.image,
      evidenceIdentity: selectedFrame.map(ScreenEvidenceIdentity.init))
  }
}

@MainActor final class AppModel: ObservableObject {
  @Published var section = "Companion"
  @Published var input = ""
  @Published var messages: [ChatLine] = []
  @Published private(set) var nextStepPreferences = FollowUpPreferences()
  @Published private var followUpRow: FollowUpRow?
  private var shownFollowUpID: UUID?
  private let nextStepDefaults: UserDefaults?
  private(set) var conversationID = UUID().uuidString
  @Published var state = "Ready"
  @Published var error: String?
  @Published var notice: String?
  @Published var busy = false
  @Published private(set) var presentingExplanation = false
  @Published private(set) var explanationPresentation: ExplanationPresentation?
  @Published private(set) var replayedDrawingID: UUID?
  private var drawingRecording: DrawingReplay.Recording?
  @Published var listening = false
  @Published var pushToTalkActive = false
  @Published var voiceInputState = "Ready"
  @Published var voiceShortcutAvailable = false
  @Published var voiceShortcutStatus = "Control+Option shortcut is not registered."
  @Published var voiceTranscript = ""
  @Published var voiceNotice: String?
  @Published private(set) var automaticTaskStatus: String?
  private let automaticRouting: Bool
  private let practice: DynamicPractice?
  private let spokenActions: VoiceActionSession
  private let taskCapture = DynamicWindowCapture()
  private var taskRunner: DynamicTaskRunner?
  private var preparation: AutomaticPreparation?
  private var taskOrigin: pid_t?
  private var typedTask: String?
  var onActionPoint: ((CGPoint?, UInt64) -> Void)?

  private func resetAutomaticTask() {
    spokenActions.cancel()
    taskRunner?.cancel()
    taskRunner = nil
    preparation?.cancel()
    preparation = nil
    taskOrigin = nil
    typedTask = nil
    automaticTaskStatus = nil
  }

  private func finishSpokenAction(_ message: String) {
    if let typedTask {
      messages.append(ChatLine(role: "user", text: typedTask))
      messages.append(ChatLine(role: "assistant", text: message))
    }
    resetAutomaticTask()
    turn = nil
    busy = false
    state = "Ready"
    voiceNotice = message
    updateBadge()
    let current = generation
    onCursorResponseStarted?(current, false)
    guard current == generation else { return }
    _ = onCursorTextPreview?(current, ProviderTextPreview(unitID: 0, text: message, isComplete: true))
  }
  @Published private(set) var microphoneLevel: Double = 0
  @Published var configuration = ProviderConfiguration.load()
  @Published var providerMode =
    UserDefaults.standard.string(forKey: "providerMode") ?? "ChatGPT via Codex"
  @Published var codexPath =
    UserDefaults.standard.string(forKey: "codexPath")
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex")
    .path
  @Published var codexModel = UserDefaults.standard.string(forKey: "codexModel") ?? ""
  @Published var guidanceModelPreference =
    GuidanceModelPreference(rawValue: UserDefaults.standard.string(forKey: "guidanceModel") ?? "")
    ?? .terra
  @Published private(set) var guidanceProviderStatus = "Terra for screen guidance"
  @Published var apiKey = ""
  @Published var scene: SceneDocument? {
    didSet {
      // Host edits and replacements revoke queued snapshots, including edits
      // that accidentally reuse the current revision. Provider commits below
      // advance the canonical tip explicitly without exposing future geometry.
      if !committingExplanationScene, scene != explanationCanonicalTip {
        if explanationPlaybackEnabled { stop() }
        explanationPresentation = nil
      }
    }
  }
  @Published var selectedNodeID: String?
  @Published var playing = true
  @Published var playTime = 0.0
  @Published var seekRevision = 0
  @Published var drawing = false
  @Published var speed = 1.0
  @Published var records: [StoredRecord] = []
  @Published var jobs: [DurableJob] = []
  @Published var search = ""
  @Published var selectedContext = ""
  @Published var contextTitle = ""
  @Published var evidence: ScreenEvidence?
  @Published var captureWindows: [CaptureWindow] = []
  @Published var showingWindowPicker = false
  @Published var windowPickerHost: CapturePickerHost = .workspace
  var lastExternalPID: pid_t = 0
  private var workspaceObserver: NSObjectProtocol?
  private var displaySubscription: AnyCancellable?
  @Published var selectedDisplay: CGDirectDisplayID?
  @Published var memoryTitle = ""
  @Published var memoryBody = ""
  @Published var connectionStatus = "Not tested"
  let spatialSelector = SpatialContextSelector()
  let runner = JobRunner()
  let browser = BrowserBridge()
  let voice: VoiceService
  let overlay: OverlayHost
  let guidanceSession = GuidanceSessionController()
  @Published private(set) var guidanceModeArmed = false
  @Published private(set) var guidanceRuntime = ActiveGuidanceRuntime()
  private var warmGuidanceProvider = CodexProvider()
  private var guidanceWarmTask: Task<Void, Never>?
  private var preparedGuidanceID: UUID?

  /// Exclusive transfer of a metadata-only connection. Once detached, cancelling
  /// the old guidance runtime cannot tear down the new owner's stream.
  private struct VoicePreparation: Sendable {
    let id: UUID
    let provider: CodexProvider
    let ready: Task<Void, Never>

    func wait() async throws {
      await withTaskCancellationHandler {
        await ready.value
      } onCancel: {
        ready.cancel()
      }
      try Task.checkCancellation()
    }

    func close() {
      ready.cancel()
      Task { await provider.endGuidanceSession(id: id) }
    }
  }

  private func takeVoicePreparation() -> VoicePreparation? {
    guard !guidanceRuntime.isActive, let id = preparedGuidanceID, let ready = guidanceWarmTask
    else { return nil }
    let value = VoicePreparation(id: id, provider: warmGuidanceProvider, ready: ready)
    warmGuidanceProvider = CodexProvider()
    guidanceWarmTask = nil
    preparedGuidanceID = nil
    return value
  }

  private var guidanceRefreshTask: Task<Void, Never>?
  private var liveObservationTask: Task<Void, Error>?
  private var liveObservationScope: GuidanceObservationScope?
  var activeGuidanceObservationScope: GuidanceObservationScope? { liveObservationScope }
  private var liveObservationSequence: UInt64 = 0
  private var liveEventSequence: UInt64 = 0
  private var liveRuntimeSerial: UInt64 = 0
  private var liveVisualRechecks = 0
  // A burst of edits is one request for fresh evidence. Keep its original
  // scope and conditional plan, never the authority to act on the old mark.
  private var editSource: ScreenEvidenceIdentity?
  private var editQuietUntil: TimeInterval = 0
  private var liveVisualProofTask: Task<Void, Never>?
  private var motionSource: (target: ProviderTarget, evidence: ScreenEvidence, expires: TimeInterval)?
  private let scrollPreview: GuidanceScrollPreview
  private var displayedGuidanceMark:
    (
      target: ProviderTarget, evidence: ScreenEvidence,
      generation: UInt64, request: ScreenGuidanceRequest?
    )?
  private var livePreferenceSubscription: AnyCancellable?
  private(set) lazy var liveObserver = ActiveGuidanceScreenObserver(
    observeSystemEvents: observesGuidanceSceneChanges,
    now: guidanceObservationClock,
    onFrame: { [weak self] scope, frame in self?.scrollPreview.offer(frame, scope: scope) }
  ) { [weak self] scope, event in
    self?.receiveGuidanceObservation(scope: scope, event: event)
  }
  var hasGuidanceInteractionHandoff: (() -> Bool)?
  var onGuidanceVisualsRevoked: ((UInt64) -> Void)?
  var onGuidanceVisibilitySuspended: ((Bool) -> Void)?
  private var guidanceSpeechTask: Task<Void, Never>?
  private var currentGuidanceSpeech: GuidanceSpeechBeatContext?
  private var pendingGuidanceLayout: GuidanceAnnotationLayout?
  private var markArrival: TimeInterval = 0
  private var explanationStop: (context: GuidanceSpeechBeatContext, earliest: TimeInterval)?
  private var pendingGuidanceMark:
    (
      context: GuidanceSpeechBeatContext, target: ProviderTarget,
      evidence: ScreenEvidence, request: ScreenGuidanceRequest?
    )?
  private lazy var guidanceSpeech = GuidanceSpeechBeatCoordinator { [weak self] context in
    guard let self else { return false }
    return context.generation == self.generation && !self.guidanceRuntime.hasHardChange
      && context.evidence.matches(self.evidence) && self.currentGuidanceSpeech == context
  }
  private var committedSceneForTurn = false
  @Published private(set) var presentingGuidance = false
  private var guidanceCaptionAvailable = false
  var onGuidanceCaptionStarted: ((String, VoiceNarrationContext, Bool) -> Bool)?
  var onCursorTargetPlanned:
    ((UInt64, ProviderTarget, ScreenEvidence, GuidanceAnnotationLayout) -> TimeInterval)?

  private var guidanceSessionSubscription: AnyCancellable?
  private var guidanceTurnToken: GuidanceTurnToken?
  private var guidanceLoadingTask: Task<Void, Never>?
  private var guidanceStatusReceived = false
  // Ephemeral only: a restored semantic workflow has no capture authorization.
  private var guidanceWorkflowCapture:
    (workflowID: UUID, selectedScope: ScreenGuidanceCaptureScope?)?
  private let observesGuidanceSceneChanges: Bool
  private let guidanceObservationClock: @MainActor () -> TimeInterval
  private(set) var guidanceSceneScope: GuidanceSceneScope?
  private var guidanceSceneExpiryTask: Task<Void, Never>?
  private lazy var guidanceSceneObserver = GuidanceSceneObserver(
    observeSystemEvents: observesGuidanceSceneChanges
  ) { [weak self] scope, reason in
    self?.guidanceSceneDidChange(scope: scope, reason: reason)
  }
  let capture = CaptureService()
  let provider = ReasoningProvider()
  var codex: CodexProvider?
  let credentials = CredentialStore()
  private(set) var store: LocalStore?
  private var turn: Task<Void, Never>?
  @Published private(set) var lastVoiceMarkTiming: String?
  private var releasedVoice: (id: UUID, time: TimeInterval)?
  private var firstMarkClock: (generation: UInt64, release: TimeInterval)?
  private var voiceStartTask: Task<Void, Never>?
  private var voiceSessionID: UUID?
  var earlyVoiceConsent: @MainActor () -> Bool = {
    UserDefaults.standard.bool(forKey: "earlyVoiceGuidance")
  }
  private var earlyVoice: EarlyVoiceGuidance?
  private var earlyFrame: Task<ScreenEvidence, Error>?
  private var earlyPID: pid_t?
  private var earlyAttempts = 0
  private var activeEarly: EarlyVoiceGuidance?
  private var indexTask: Task<Void, Never>?
  private var heldText: GuidanceNavigationText?
  private var heldIndex: (ScreenEvidence, VisibleFormIndex)?
  private var voiceMode: VoiceInputMode?
  private var voiceDraftGuard: VoiceDraftGuard?
  private var voiceGuidanceContinuation: ManualGuidanceVoiceContinuation?
  private let screenGuidanceEnabled: @MainActor () -> Bool
  private let guidanceForegroundPID: @MainActor () -> pid_t?
  private let scopedGuidanceRefresh: (@MainActor (ScreenEvidence) async throws -> ScreenEvidence)?
  /// Internal acquisition dependency for deterministic acceptance. The normal
  /// app uses the native preparation/capture transaction below.
  private let automaticGuidanceCapture:
    (@MainActor (ScreenGuidanceRequest, UInt64, UInt64, pid_t?) async throws -> ScreenEvidence)?
  private let responseStream: ReasoningTurnStream?
  private let selectedWindowVisibility: @MainActor (ScreenEvidence, CGRect) -> Bool
  private var turnSpeaksAloud = false
  private var generation: UInt64 = 0
  var taskGeneration: UInt64 { generation }
  /// Only a successfully recognized held utterance transfers compact HUD ownership.
  var onVoiceResponseSubmitted: ((UInt64, UInt64) -> Void)?
  var onCursorInputStarted: ((UInt64) -> Void)?
  var onGuidancePreview: ((UInt64, CGRect?) -> Void)?
  private let checkingPanel: GuidanceCheckingPanel
  private var checkingTask: Task<Void, Never>?
  private var previewOwner: UUID?
  private var previewRect: CGRect?
  private var nextHint: GuidanceLookahead?
  private var refreshHint: GuidanceLookahead?
  // Only the first check after a click can be preempted by a late page render.
  // Subsequent animation must not continually cancel the replacement inference.
  private var postClickGeneration: UInt64?
  private var delayedPageScope: ScreenEvidenceIdentity?
  private var hintSource: ProviderTarget?
  var onCursorResponseStarted: ((UInt64, Bool) -> Void)?
  var onCursorTextPreview: ((UInt64, ProviderTextPreview) -> Bool)?
  var onCursorTargetAccepted: ((UInt64, ProviderTarget, ScreenEvidence) -> TimeInterval)?
  var onScreenGuidanceTargetAccepted:
    ((ProviderTarget, ScreenEvidence, UInt64, ScreenGuidanceRequest) -> Void)?
  /// Read-only opt-in acceptance guard. It neither grants capture authority
  /// nor replaces the exact source/foreground/generation checks below.
  var validateGuidanceRefreshScope: ((ScreenEvidence) -> Bool)?
  var onCursorCancelled: ((UInt64) -> Void)?
  var onNarrationCaptionStarted: ((String, VoiceNarrationContext, Bool) -> Bool)?
  var onNarrationCaptionUpdate: ((VoiceUtteranceUpdate) -> Void)?
  var onNarrationCaptionFinished: ((VoiceNarrationContext) -> Void)?
  var onExplanationNarrationEvent: ((VoiceUtteranceUpdate) -> Void)?
  var onExplanationPresentationChanged: ((ExplanationPresentation) -> Void)?
  var onExplanationFocusStarted: ((VoiceNarrationContext, ExplanationPresentation) -> Void)?
  var onExplanationFocusEnded: ((VoiceNarrationContext) -> Void)?
  var onManualGuidanceVoiceStart: (() -> ManualGuidanceStep?)?
  var onPrepareScreenGuidance: ((UInt64, pid_t) async throws -> Void)?
  private(set) var responsePolicy = ResponsePolicy.resolve(text: "", screenGuidanceEnabled: false)
  private var outputSceneIncludesExistingNotebook = false
  private var acceptedGuidanceTarget = false
  private var guidanceNarration: String?
  private var narrationGate = TurnNarrationGate()
  private let explanationPlayback = ExplanationPlayback()
  private var explanationPlaybackEnabled = false
  private var explanationCanonicalTip: SceneDocument?
  private var committingExplanationScene = false
  private var narratedPointing: NarratedPointing? {
    didSet {
      if narratedPointing == nil {
        teachingLanding?.task.cancel()
        teachingLanding = nil
      }
    }
  }
  private var teachingLanding: (task: Task<Void, Never>, latestEnd: Int)?
  private var unspokenPresentationID: UUID?
  var lessonWritingPending: () -> Bool = { false }
  private var lessonCompletionTask: Task<Void, Never>?
  private var lessonHold: (owner: VoiceNarrationContext, deadline: TimeInterval, settle: TimeInterval)?
  private var currentExplanationNarration: (context: VoiceNarrationContext, text: String)? {
    didSet {
      guard oldValue?.context != currentExplanationNarration?.context else { return }
      lessonCompletionTask?.cancel()
      lessonCompletionTask = nil
      lessonHold = nil
    }
  }
  private var explanationRenderWait: Task<Void, Never>?
  private var explanationRenderWaitID: UUID?
  var explanationDisplayDocument: SceneDocument? { explanationPresentation?.document ?? scene }
  private var guidanceTurnStage: GuidanceTurnStage?
  private(set) var cursorFailureGeneration: UInt64?
  private(set) var activeGuidanceRequest: ScreenGuidanceRequest?
  private var receivedTextPreview = false
  var capturePublicationRevision: UInt64 { captureGate.generation }
  var captureResultID: UUID? { evidence?.frameID }
  private var scenePresentedForTurn = false
  private var outputSceneBinding: NotebookTurnBinding?
  private var captureTask: Task<Void, Never>?
  private var windowPickerTask: Task<Void, Never>?
  private var windowPickerRequestID: UUID?
  private var captureGate = CapturePublicationGate()
  /// Assigned only by successful explicit captures. Cancelling pending work
  /// does not remove the scope of an attachment that is still selected.
  private var explicitManualEvidence: ScreenEvidenceIdentity?
  private var selectedContextIsScreenDerived = false
  private(set) var selectedCaptureSelectionID: UUID?
  private var invalidatedManualGuidanceScope = false
  private var undoStack: [SceneDocument] = []
  private var redoStack: [SceneDocument] = []
  private var timer: Timer?
  private var lastTick = ProcessInfo.processInfo.systemUptime
  private var badge: NSPanel?
  var onOpen: (() -> Void)?
  var onCompanionRequested: (() -> Void)?
  var onGeneratedImage: ((GeneratedPicture) -> Bool)?
  var onDismissGeneratedImage: (() -> Void)?
  var onSceneReady: (() -> Void)?
  /// Native presentation owns visibility and document identity. A sidebar or
  /// an unrelated utility window cannot authorize edits to a retained scene.
  var isScenePresentationVisible: ((String) -> Bool)?
  private var trace: [[String: String]] = []
  init(
    acceptanceMode: Bool = false, store: LocalStore? = nil, practice: DynamicPractice? = nil,
    voice suppliedVoice: VoiceService? = nil,
    observeGuidanceSceneChanges: Bool? = nil,
    guidanceForegroundPID: @escaping @MainActor () -> pid_t? = {
      NSWorkspace.shared.frontmostApplication?.processIdentifier
    },
    presentGuidancePanel: @escaping @MainActor (AnnotationPanel) -> Void = { $0.orderFrontRegardless() },
    guidanceObservationClock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    screenGuidanceEnabled: @escaping @MainActor () -> Bool = {
      CursorCompanionPreferences.load().screenGuidanceEnabled
    },
    scopedGuidanceRefresh: (@MainActor (ScreenEvidence) async throws -> ScreenEvidence)? = nil,
    automaticGuidanceCapture:
      (@MainActor (ScreenGuidanceRequest, UInt64, UInt64, pid_t?) async throws -> ScreenEvidence)? =
      nil,
    responseStream: ReasoningTurnStream? = nil,
    selectedWindowVisibility: @escaping @MainActor (ScreenEvidence, CGRect) -> Bool = {
      GuidanceSelectedWindowCheck.permits(evidence: $0, targetRect: $1)
    }
  ) {
    self.practice = acceptanceMode ? practice : nil
    automaticRouting = !acceptanceMode || practice != nil
    if acceptanceMode, let practice {
      let pid = practice.pid
      spokenActions = VoiceActionSession(foreground: {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == pid ? pid : nil
      })
    } else {
      spokenActions = VoiceActionSession()
    }
    nextStepDefaults = acceptanceMode ? nil : .standard
    checkingPanel = GuidanceCheckingPanel(present: presentGuidancePanel)
    overlay = OverlayHost(foregroundPID: guidanceForegroundPID, presentPanel: presentGuidancePanel)
    self.guidanceObservationClock = guidanceObservationClock
    scrollPreview = GuidanceScrollPreview(now: guidanceObservationClock, presentPanel: presentGuidancePanel)
    self.voice = suppliedVoice ?? VoiceService()
    self.store = store
    self.observesGuidanceSceneChanges = observeGuidanceSceneChanges ?? !acceptanceMode
    self.screenGuidanceEnabled = screenGuidanceEnabled
    self.guidanceForegroundPID = guidanceForegroundPID
    self.scopedGuidanceRefresh = scopedGuidanceRefresh
    self.automaticGuidanceCapture = automaticGuidanceCapture
    self.responseStream = responseStream
    self.selectedWindowVisibility = selectedWindowVisibility
    if let data = nextStepDefaults?.data(forKey: FollowUpPreferences.key),
      let saved = try? JSONDecoder().decode(FollowUpPreferences.self, from: data)
    { nextStepPreferences = saved }
    if !acceptanceMode {
      if store == nil {
        do {
          let url = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[
              0
            ]
            .appendingPathComponent("OpenCompanion", isDirectory: true)
          try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
          self.store = try LocalStore(url: url.appendingPathComponent("library.sqlite"))
        } catch { self.error = "Local library could not open: \(error.localizedDescription)" }
      }
      apiKey =
        (try? credentials.load(
          service: "org.opencompanion.provider", account: configuration.endpoint))
        .flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
    if let store = self.store { guidanceSession.setStore(store) }
    livePreferenceSubscription = NotificationCenter.default.publisher(
      for: .cursorCompanionPreferencesDidChange
    ).sink { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if !self.screenGuidanceEnabled() { self.setGuidanceModeArmed(false) }
      }
    }
    configureGuidanceSpeech()

    guidanceSession.onPersisted = { [weak self] in Task { await self?.reload() } }
    guidanceSessionSubscription = guidanceSession.objectWillChange.sink { [weak self] in
      self?.objectWillChange.send()
    }
    voice.onState = { [weak self] state in
      guard let self else { return }
      if !self.listening {
        self.state =
          state == "Ready" && (self.busy || self.presentingExplanation || self.presentingGuidance)
          ? "Thinking" : state
        self.updateBadge()
      }
    }
    voice.onInputState = { [weak self] snapshot in self?.acceptVoiceState(snapshot) }
    voice.onInputLevel = { [weak self] id, level in
      guard let self, self.voiceSessionID == id else { return }
      let value =
        self.voiceInputState == VoiceInputPhase.listening.label && level.isFinite
        ? min(1, max(0, level)) : 0
      if self.microphoneLevel != value { self.microphoneLevel = value }
    }
    voice.onTranscript = { [weak self] id, mode, text, _ in
      self?.acceptVoiceTranscript(id: id, mode: mode, text: text)
    }
    spokenActions.missingControl = { [weak self] text, pid in
      guard let self, self.automaticTaskStatus != nil else { return }
      self.taskOrigin = pid
      self.performAutomatic(text, route: .interpret, final: true, voiceOnly: self.typedTask == nil,
        inspectAfterLookup: true)
    }
    spokenActions.finished = { [weak self] message in self?.finishSpokenAction(message) }
    voice.onInputCompletion = { [weak self] completion in self?.completeVoiceInput(completion) }
    voice.onInputError = { [weak self] id, error in
      guard let self, self.voiceSessionID == id else { return }
      self.resetAutomaticTask()
      self.voiceSessionID = nil
      self.voiceMode = nil
      self.listening = false
      self.pushToTalkActive = false
      self.microphoneLevel = 0
      self.endActiveGuidanceRuntime()
      self.guidanceSession.pause()
      self.showError(error)
      self.state = "Ready"
      self.updateBadge()
    }
    voice.onInputNotice = { [weak self] id, notice in
      guard let self, self.voiceSessionID == id else { return }
      self.notice = notice
      self.voiceNotice = notice
    }
    voice.onSpeechEvent = { [weak self] event in self?.record(event) }
    voice.onUtteranceUpdate = { [weak self] update in self?.acceptNarrationUpdate(update) }
    explanationPlayback.onPresent = { [weak self] presentation in
      guard let self, self.explanationPlaybackEnabled,
        presentation.generation == self.generation,
        self.scene == self.explanationCanonicalTip
      else { return }
      self.unspokenPresentationID = presentation.beatID
      self.explanationPresentation = presentation
      self.record("explanation.visual.released")
      self.explanationRenderWait?.cancel()
      self.explanationRenderWaitID = nil
      if ExplanationOverlay.hasRenderableContent(presentation.document) {
        self.explanationRenderWaitID = presentation.beatID
        self.explanationRenderWait = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          guard let self, self.explanationPlaybackEnabled,
            self.explanationPresentation == presentation,
            self.explanationRenderWaitID == presentation.beatID
          else { return }
          self.finishTurnFailure(
            error: ProviderError.message(
              "The explanation surface could not present this step. Ask again."),
            generation: presentation.generation, policy: self.responsePolicy)
        }
      }
      self.onExplanationPresentationChanged?(presentation)
      guard self.explanationPlaybackEnabled, self.explanationPresentation == presentation else {
        return
      }
      if !self.scenePresentedForTurn {
        self.scenePresentedForTurn = true
        self.onSceneReady?()
      }
    }
    explanationPlayback.onNarration = { [weak self] context, text in
      self?.startExplanationNarration(context: context, text: text)
    }
    explanationPlayback.onActivityChanged = { [weak self] active in
      guard let self else { return }
      self.presentingExplanation = active
      if !active && !self.busy && !self.voice.hasPendingSpeech { self.state = "Ready" }
    }
    if !acceptanceMode {
      lastExternalPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
      workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
      ) { [weak self] notification in
        let pid =
          (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
          .processIdentifier
        // The observer's .main queue preserves the recorded activation order;
        // deferred tasks must not clear a newer guide after a rapid round trip.
        MainActor.assumeIsolated {
          guard let self, let pid, pid != ProcessInfo.processInfo.processIdentifier else { return }
          self.lastExternalPID = pid
          self.scrollPreview.stop()
          self.overlay.clear()
        }
      }
    }
    displaySubscription = NotificationCenter.default.publisher(
      for: NSApplication.didChangeScreenParametersNotification
    ).sink { [weak self] _ in
      MainActor.assumeIsolated { self?.invalidateScreenEvidence() }
    }
    if !acceptanceMode {
      Task {
        await reload()
        startJobs()
      }
    }
  }
  func record(_ event: String) {
    trace.append([
      "event": event, "time": String(ProcessInfo.processInfo.systemUptime),
      "generation": String(generation),
    ])
    if trace.count > 10000 { trace.removeFirst(1000) }
  }
  var diagnosticEvents: [[String: String]] { trace }
  func showError(_ error: Error) { self.error = error.localizedDescription }
  func reload() async {
    guard let store else { return }
    do {
      records = try await store.records(query: search, includeConversationPayloads: false)
      jobs = try await store.jobs()
    } catch { showError(error) }
  }
  func saveSettings() {
    do {
      configuration.save()
      UserDefaults.standard.set(providerMode, forKey: "providerMode")
      UserDefaults.standard.set(codexPath, forKey: "codexPath")
      UserDefaults.standard.set(codexModel, forKey: "codexModel")
      UserDefaults.standard.set(guidanceModelPreference.rawValue, forKey: "guidanceModel")
      if apiKey.isEmpty {
        try credentials.delete(
          service: "org.opencompanion.provider", account: configuration.endpoint)
      } else {
        try credentials.save(
          Data(apiKey.utf8), service: "org.opencompanion.provider", account: configuration.endpoint)
      }
      notice = "Settings saved. Credentials are stored in Keychain."
    } catch { showError(error) }
  }
  func testConnection() {
    saveSettings()
    connectionStatus = "Testing a live request…"
    Task {
      do {
        if providerMode == "ChatGPT via Codex" {
          let adapter = CodexProvider()
          codex = adapter
          let received = ReceiptFlag()
          try await adapter.stream(
            executable: codexPath, model: codexModel,
            messages: [
              ChatLine(
                role: "user",
                text: "Reply using one JSON line: {\"type\":\"text\",\"text\":\"Ready\"}")
            ], context: "", image: nil, scene: nil
          ) { _ in await received.mark() }
          connectionStatus =
            await received.value ? "Live ChatGPT-plan request completed." : "No accepted content."
        } else {
          connectionStatus = try await provider.test(configuration: configuration, key: apiKey)
        }
      } catch { connectionStatus = error.localizedDescription }
    }
  }
  private var notebookContextIsVisible: Bool {
    guard replayedDrawingID == nil, section == "Notebook", let documentID = scene?.id else {
      return false
    }
    return isScenePresentationVisible?(documentID) == true
  }

  func send() {
    if automaticRouting, selectedContext.isEmpty, explicitManualEvidence == nil,
      !invalidatedManualGuidanceScope, !guidanceRuntime.isActive,
      FollowUpPreferences.requestedSetting(input) == nil {
      let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
      let route = automaticRoute(text)
      if route == .guide {
        send(textOverride: nil, voiceOnly: false, speakAloud: false, forceGuide: true)
        return
      }
      if route != .ordinary {
        stop()
        input = ""
        beginAutomaticInput()
        typedTask = text
        performAutomatic(text, route: route, final: true, voiceOnly: false)
        return
      }
    }
    send(textOverride: nil, voiceOnly: false, speakAloud: false)
  }

  var availableFollowUps: FollowUpRow? {
    guard let row = followUpRow, row.generation == generation,
      row.id == messages.last?.id, messages.last?.role == "assistant",
      nextStepPreferences.allows(at: Date()), responsePolicy.route == .conversation,
      !busy, !listening, !pushToTalkActive, !presentingExplanation, !presentingGuidance,
      !voice.hasPendingSpeech, !guidanceRuntime.isActive, error == nil, input.isEmpty,
      !showingWindowPicker, selectedContext.isEmpty, explicitManualEvidence == nil
    else { return nil }
    return row
  }

  func didShowFollowUps(_ id: UUID) {
    if availableFollowUps?.id == id { shownFollowUpID = id }
  }

  func chooseFollowUp(_ question: String, rowID: UUID) {
    guard let row = availableFollowUps, row.id == rowID, row.questions.contains(question) else {
      return
    }
    clearFollowUps()
    nextStepPreferences.reset(enabled: true)
    saveNextStepPreferences()
    send(textOverride: question, voiceOnly: false, speakAloud: false)
  }

  func setNextStepsEnabled(_ enabled: Bool) {
    clearFollowUps()
    nextStepPreferences.reset(enabled: enabled)
    saveNextStepPreferences()
  }

  private func clearFollowUps(countUntapped: Bool = false) {
    if countUntapped, let shownFollowUpID, followUpRow?.id == shownFollowUpID {
      nextStepPreferences.recordUntappedRow(at: Date())
      saveNextStepPreferences()
    }
    if followUpRow != nil { followUpRow = nil }
    shownFollowUpID = nil
  }

  private func saveNextStepPreferences() {
    if let nextStepDefaults, let data = try? JSONEncoder().encode(nextStepPreferences) {
      nextStepDefaults.set(data, forKey: FollowUpPreferences.key)
    }
  }

  private func send(
    textOverride: String?, voiceOnly: Bool, speakAloud: Bool,
    guidanceRequest: ScreenGuidanceRequest? = nil,
    expectedGuidanceForegroundPID: pid_t? = nil,
    transcriptText: String? = nil, continuingWorkflow: Bool = false,
    automaticSceneRecheck: Bool = false, recoveringMissingTarget: Bool = false,
    retainedFrameScope: ScreenEvidenceIdentity? = nil, preview: GuidanceLookahead? = nil,
    early: EarlyVoiceGuidance? = nil, preparedText: GuidanceNavigationText? = nil,
    indexedField: (ScreenEvidence, ProviderTarget)? = nil, forceGuide: Bool = false
  ) {
    var transferred = false
    defer { if !transferred { early?.cancel() } }
    let text = (textOverride ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return }
    if guidanceRequest == nil, let enabled = FollowUpPreferences.requestedSetting(text) {
      setNextStepsEnabled(enabled)
      if textOverride == nil { input = "" }
      let confirmation = enabled ? "Next-step suggestions are on." : "Next-step suggestions are off."
      notice = confirmation
      if voiceOnly { voiceNotice = confirmation }
      if !busy, !presentingExplanation, !presentingGuidance, !guidanceRuntime.isActive {
        messages.append(ChatLine(role: "user", text: text))
        messages.append(ChatLine(role: "assistant", text: confirmation))
        Task { await persistConversation() }
      }
      return
    }
    let guidanceEnabled = screenGuidanceEnabled()
    guard guidanceRequest == nil || guidanceEnabled else {
      notice = "Screen guidance is disabled. Enable it before continuing this guide."
      if voiceOnly { voiceNotice = notice }
      return
    }
    let ordinaryPolicy = ResponsePolicy.resolve(
      text: text, screenGuidanceEnabled: guidanceEnabled,
      explicitGuidance: guidanceRequest != nil, inNotebook: notebookContextIsVisible,
      hasNotebook: scene != nil, hasPreviousTopic: messages.contains { $0.role == "user" })
    let policy: ResponsePolicy
    if guidanceRequest == nil, (forceGuide || (!automaticRouting && guidanceModeArmed)), guidanceEnabled,
      ordinaryPolicy.route != .notebook, ordinaryPolicy.permitsScreenEvidence,
      !ResponsePolicy.isExplicitTextOnly(text)
    {
      policy = ResponsePolicy.resolve(
        text: text, screenGuidanceEnabled: true, explicitGuidance: true)
    } else {
      policy = ordinaryPolicy
    }
    // Internal refreshes are scoped perception requests. If routing declines
    // screen access, pause instead of answering from unrelated chat history.
    if retainedFrameScope != nil && policy.route != .screenGuidance {
      stop()
      notice = "Resume guidance to check the screen again."
      return
    }
    let liveFollowup =
      guidanceRuntime.isActive && guidanceRequest == nil
      && policy.route == .screenGuidance
      && GuidanceFollowupContext.isShortContinuation(text)
    let continuingWorkflow = continuingWorkflow || liveFollowup

    let inputPlan = ResponseInputPlan.resolve(
      policy: policy, voiceOnly: voiceOnly, selectedContext: selectedContext, evidence: evidence,
      explicitManualEvidence: explicitManualEvidence,
      selectedContextIsScreenDerived: selectedContextIsScreenDerived)
    guard
      !(policy.route == .screenGuidance && !voiceOnly
        && inputPlan.requiresFreshGuidanceCapture && invalidatedManualGuidanceScope)
    else {
      notice =
        "The selected screen context changed. Recapture that window or region, or remove screen context before asking for current-screen guidance."
      return
    }
    // Preserve only explicitly selected capture scope. A prior automatic
    // guidance image is not a user-selected attachment for a later question.
    let declaredGuidance: ScreenGuidanceRequest?
    do {
      if policy.route == .screenGuidance {
        if let guidanceRequest {
          if let scope = guidanceRequest.selectedScope, !ownsSelectedGuidanceScope(scope) {
            throw ProviderError.message(
              "The selected area changed. Choose a screen before continuing this guide.")
          }
          declaredGuidance = guidanceRequest
        } else {
          let scope = inputPlan.evidenceIdentity == nil ? nil : try currentSelectedGuidanceScope()
          declaredGuidance = ScreenGuidanceRequest(
            prompt: liveFollowup ? guidanceRuntime.goal : text,
            step: liveFollowup ? (guidanceSession.workflow?.checks.count ?? 0) : 0,
            speakAloud: speakAloud,
            selectedScope: liveFollowup ? guidanceRuntime.selectedScope : scope)
        }
      } else {
        declaredGuidance = nil
      }
    } catch {
      showError(error)
      return
    }
    let previousGuidanceInstruction =
      !recoveringMissingTarget && (declaredGuidance?.step ?? 0) > 0
      ? messages.last(where: { $0.role == "assistant" }).map { String($0.text.prefix(800)) } : nil
    let sourceGeneration = generation
    if declaredGuidance == nil { guidanceSession.pause() }
    if automaticRouting { guidanceModeArmed = declaredGuidance != nil && guidanceEnabled }
    let liveTurn = guidanceModeArmed && declaredGuidance != nil
    if liveTurn, let request = declaredGuidance {
      if !guidanceRuntime.isActive || !continuingWorkflow {
        let preparedID = guidanceRuntime.isActive ? nil : preparedGuidanceID
        endActiveGuidanceRuntime(preservingPrewarm: preparedID != nil)
        liveRuntimeSerial &+= 1
        guidanceRuntime.start(
          id: preparedID ?? UUID(), goal: request.prompt,
          speakAloud: request.speakAloud, selectedScope: request.selectedScope)
        liveVisualRechecks = 0
        preparedGuidanceID = nil
      }
      guidanceRefreshTask?.cancel()
      guidanceRefreshTask = nil
      if !automaticSceneRecheck || editSource == nil { liveObserver.watchEntry(nil) }
      guidanceRuntime.check()
      if continuingWorkflow { guidanceSession.pause() }
    }
    // A late layout notification can interrupt the first capture of a new page.
    // Keep the same untrusted prediction through that retry, never its coordinates.
    let editDeadline = automaticSceneRecheck ? editQuietUntil : 0
    if !automaticSceneRecheck { editSource = nil }
    editQuietUntil = 0
    refreshHint = liveTurn && preview?.route != nil ? preview : nil
    let continuingScroll = automaticSceneRecheck && liveTurn && continuingWorkflow
      && scrollPreview.scope != nil && scrollPreview.scope == liveObservationScope
    // Take the unused handshake before ordinary turn cancellation. Typed
    // questions, edits, pictures and existing guides keep their own routing.
    let lessonPreparation =
      voiceOnly && policy.route == .notebook && !policy.includesExistingNotebook
        && providerMode == "ChatGPT via Codex" ? takeVoicePreparation() : nil
    cancelActiveTurn(preservingLiveGuidance: liveTurn, preservingScrollPreview: continuingScroll)
    var workflowToken: GuidanceTurnToken?
    if let request = declaredGuidance {
      do {
        if !continuingWorkflow || guidanceSession.workflow == nil {
          try guidanceSession.start(goal: request.prompt, speakAloud: request.speakAloud)
        }
        workflowToken = try guidanceSession.beginCheck(sceneChange: automaticSceneRecheck)
        if let workflowToken {
          guidanceWorkflowCapture = (workflowToken.workflowID, request.selectedScope)
        }
      } catch {
        showError(error)
        guidanceSession.pause()
        return
      }
    }
    guidanceTurnToken = workflowToken
    guidanceStatusReceived = false
    let savedGuidanceContext = workflowToken == nil ? "" : guidanceSession.plannerContext
    if textOverride == nil { input = "" }
    turnSpeaksAloud = speakAloud
    voiceNotice = nil
    error = nil
    activeGuidanceRequest = declaredGuidance
    var outputPolicy = policy
    outputPolicy.requestsNextSteps =
      policy.route == .conversation && nextStepPreferences.allows(at: Date())
    let turnPolicy = outputPolicy
    let current = beginResponseGeneration(turnPolicy)
    record("response.route.\(policy.route.rawValue)")
    acceptedGuidanceTarget = false
    guidanceNarration = nil
    let captureToken = captureGate.generation
    scenePresentedForTurn = false
    busy = true
    state = "Thinking"
    receivedTextPreview = false
    onCursorResponseStarted?(current, policy.route == .screenGuidance)
    if voiceOnly { onVoiceResponseSubmitted?(sourceGeneration, current) }
    updateBadge()
    record("turn.declaredEnd.textSubmit")
    // Provider control instructions never become visible or persisted messages.
    // Guidance history below still receives the full private continuation text.
    let question = ChatLine(role: "user", text: transcriptText ?? text)
    if !recoveringMissingTarget { messages.append(question) }
    if policy.allowsNotebook { drawingRecording = .init(questionID: question.id) }
    // Guidance needs the current goal and preceding step, rather than unrelated
    // lesson/chat history that increases both latency and evidence ambiguity.
    let history: [ChatLine]
    if policy.route == .screenGuidance {
      history =
        (previousGuidanceInstruction.map { [ChatLine(role: "assistant", text: $0)] } ?? [])
        + [
          ChatLine(
            role: "user",
            text: liveFollowup
              ? "Original user goal: " + (declaredGuidance?.prompt ?? text)
                + "\nCurrent follow-up: " + text : text)
        ]
    } else if policy.allowsNotebook && !policy.includesExistingNotebook {
      history = GuidanceFollowupContext.visualHistory(Array(messages.dropLast()), current: text)
    } else {
      history = messages
    }
    let activeScene = policy.includesExistingNotebook ? scene : nil
    let config = configuration
    let key = apiKey
    let guidanceModel = guidanceModelPreference
    let turnProviderMode = providerMode
    let turnCodexPath = codexPath
    let turnCodexModel = codexModel
    // Voice can prepare on key-down. A typed guide can overlap the same
    // account/catalog handshake with capture, before any image is submitted.
    if liveTurn { prepareLiveGuidanceProvider() }
    activeEarly = early
    transferred = true
    turn = Task { [weak self] in
      defer {
        lessonPreparation?.close()
        early?.cancel()
        if self?.activeEarly === early { self?.activeEarly = nil }
      }
      guard let self else { return }
      do {
        if policy.route == .picture {
          guard turnProviderMode == "ChatGPT via Codex" else {
            throw ProviderError.message("Select ChatGPT via Codex in Settings to generate an image.")
          }
          let adapter = CodexProvider()
          self.codex = adapter
          let prompt = GeneratedPicture.prompt(current: text, previous: self.messages.dropLast().last { $0.role == "user" }?.text)
          let picture = try await adapter.generatePicture(
            executable: turnCodexPath, model: turnCodexModel, prompt: prompt, title: text,
            onStage: { [weak self] stage in
              await self?.acceptPictureStage(stage, generation: current)
            })
          try Task.checkCancellation()
          guard current == self.generation else { throw CancellationError() }
          guard self.onGeneratedImage?(picture) == true else {
            throw ProviderError.message("The image was generated, but the image panel could not be shown.")
          }
          self.record("picture.presented")
          let receipt = "Your image is ready."
          self.messages.append(ChatLine(role: "assistant", text: receipt))
          self.busy = false
          self.state = "Ready"
          self.speakNarration(receipt)
          self.updateBadge()
          await self.persistConversation()
          return
        }
        let turnContext: String
        let turnImage: Data?
        let turnEvidence: ScreenEvidenceIdentity?
        if let request = declaredGuidance {
          let frame: ScreenEvidence
          if let scope = request.selectedScope {
            guard self.ownsSelectedGuidanceScope(scope), let selected = self.evidence else {
              throw CancellationError()
            }
            frame = try await self.prepareSelectedGuidanceEvidence(
              ScreenEvidenceIdentity(selected), generation: current, captureToken: captureToken,
              selectedScope: scope)
          } else {
            frame = try await self.prepareAutomaticGuidanceEvidence(
              request: request, generation: current, captureToken: captureToken,
              expectedForegroundPID: expectedGuidanceForegroundPID, retainedScope: retainedFrameScope,
              preparedText: self.earlyVoiceConsent() ? preparedText : nil)
          }
          if let scope = retainedFrameScope {
            guard frame.frameID != scope.frameID, frame.foregroundPID == scope.foregroundPID,
              frame.displayID == scope.displayID, frame.windowID == scope.windowID,
              frame.screenRect == scope.screenRect
            else {
              throw ProviderError.message("The guidance area changed. Resume on the intended screen.")
            }
          }
          turnContext =
            frame.semanticText + (savedGuidanceContext.isEmpty ? "" : "\n\n" + savedGuidanceContext)
          turnImage = frame.image
          turnEvidence = ScreenEvidenceIdentity(frame)
        } else {
          turnContext = inputPlan.context
          turnImage = inputPlan.image
          turnEvidence = inputPlan.evidenceIdentity
        }
        try Task.checkCancellation()
        guard current == self.generation else { throw CancellationError() }
        if liveTurn, let frame = self.evidence {
          self.startLiveGuidanceObservation(
            foregroundPID: frame.foregroundPID, sourceRect: frame.screenRect,
            displayID: frame.displayID)
          try await self.awaitLiveGuidanceObservation(generation: current)
          if automaticSceneRecheck { self.bridgeGuidanceMotion(with: frame) }
          // A failed condition may mean the user entered the wrong value.
          // Never suggest moving on while a conditional check is unresolved.
          if let preview, !preview.requiresProof {
            self.checkPossibleDestination(frame: frame, generation: current) {
              await preview.destination(in: frame)
            }
          }
        }
        let guidanceBinding: ScreenGuidanceTurnBinding?
        if policy.route == .screenGuidance, let frame = self.evidence,
          turnEvidence?.matches(frame) == true
        {
          guidanceBinding = ScreenGuidanceTurnBinding(source: frame)
        } else {
          guidanceBinding = nil
        }
        let handler: @Sendable (ProviderUnit) async throws -> Void = { [weak self] unit in
          try Task.checkCancellation()
          try await self?.acceptProviderUnit(
            unit, generation: current, expectedEvidence: turnEvidence,
            guidanceBinding: guidanceBinding, captureToken: captureToken)
        }
        var confirmedLocally = false
        if liveTurn, let frame = self.evidence, let request = declaredGuidance,
          let turnEvidence, turnEvidence.matches(frame)
        {
          let target: ProviderTarget?
          let first = !continuingWorkflow && request.step == 0
          let goal = VoiceGoal.core(request.prompt, partial: false)
          if let preview, preview.requiresProof {
            self.record("guidance.local.check")
            target = await preview.confirmed(in: frame, goal: self.guidanceRuntime.goal)
          } else if first {
            if let direct = DirectGuidance.target(for: request.prompt, in: frame) {
              target = direct
            } else if GuidanceFirstNavigation.supports(goal) {
              target = await GuidanceLocalPlan.bounded {
                await GuidanceFirstNavigation.target(for: goal, in: frame)
              }
            } else {
              target = nil
            }
          } else {
            target = nil
          }
          try Task.checkCancellation()
          guard current == self.generation, self.activeGuidanceRequest == request,
            self.captureGate.permits(captureToken, cancelled: false),
            turnEvidence.matches(self.evidence)
          else { throw CancellationError() }
          if let target, !self.guidanceRuntime.isDirty,
            self.guidanceForegroundPID() == frame.foregroundPID,
            ProcessInfo.processInfo.systemUptime - frame.capturedAt < 2,
            let rect = ScreenGuidancePolicy.targetRect(target, in: frame.screenRect),
            frame.windowID == nil || self.selectedWindowVisibility(frame, rect)
          {
            // The same binding, workflow limits, native overlay and interaction
            // lease apply. A local step cannot report completion of the goal.
            try await handler(ProviderUnit(type: "target", target: target))
            guard current == self.generation, self.acceptedGuidanceTarget else {
              throw CancellationError()
            }
            if first {
              // A fast click may arrive before a separate model plan. Keep only
              // label predictions and require independent proof on the next page.
              let steps = GuidanceFirstNavigation.predictions(for: goal, first: target)
              self.prepareRoute(steps, previous: target, source: frame)
              self.record("guidance.first.confirmed")
            } else {
              self.nextHint = preview?.following(target, on: frame)
            }
            if preview?.route != nil { self.record("guidance.route.confirmed") }
            self.record("guidance.local.confirmed")
            confirmedLocally = true
          } else if preview?.requiresProof == true {
            // Some apps leave the entire page unchanged for a few hundred
            // milliseconds after mouse-up. Give a new frame priority. If the
            // observer misses the transition, inspect the same scope once.
            if self.postClickGeneration == current, let preview, preview.route != nil,
              preview.source.image == frame.image
            {
              try await Task.sleep(for: .milliseconds(350))
              guard current == self.generation, self.postClickGeneration == current,
                turnEvidence.matches(self.evidence), !self.guidanceRuntime.isDirty
              else { throw CancellationError() }
              self.postClickGeneration = nil
              self.delayedPageScope = turnEvidence
              self.record("guidance.navigation.unchangedRetry")
              self.receiveLiveGuidanceDirty(reason: "visualTargetChanged")
              return
            }
            // Only an exact local match can advance during the typing debounce.
            // Give more keystrokes time to invalidate this check before upload.
            let remaining = editDeadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
              try await Task.sleep(for: .seconds(remaining))
              guard current == self.generation, turnEvidence.matches(self.evidence),
                !self.guidanceRuntime.isDirty else { throw CancellationError() }
            }
            self.record("guidance.local.fallback")
          }
        }
        var anchor: VoicePlanAnchor?
        if !confirmedLocally, liveTurn, let (old, field) = indexedField, let frame = self.evidence,
          turnEvidence?.matches(frame) == true, declaredGuidance?.selectedScope == nil,
          let target = try? await VoiceTargetRebind.verified(
            target: field, original: old, refreshed: frame),
          self.earlyVoiceConsent(), current == self.generation, !self.guidanceRuntime.isDirty
        {
          try await handler(ProviderUnit(type: "target", target: target))
          guard current == self.generation, self.acceptedGuidanceTarget else {
            throw CancellationError()
          }
          self.record("guidance.index.confirmed")
          anchor = VoicePlanAnchor(field: target, frame: frame)
        }
        let planAnchor = anchor
        let deliver: @Sendable (ProviderUnit) async throws -> Void = { unit in
          if let planAnchor {
            if await planAnchor.accepts(unit) {
              try await handler(unit)
            } else if unit.type == "target", let route = unit.route {
              var hint = ProviderUnit(type: "lookahead")
              hint.route = route
              if await planAnchor.accepts(hint) { try await handler(hint) }
            }
            return
          }
          try await handler(unit)
        }
        if !confirmedLocally, liveTurn, let early, let frame = self.evidence,
          turnEvidence?.matches(frame) == true, declaredGuidance?.selectedScope == nil
        {
          confirmedLocally = try await self.admitEarlyVoice(
            early, frame: frame, generation: current, handler: deliver, planningOnly: anchor != nil)
          if !confirmedLocally { self.record("guidance.early.fallback") }
          if anchor != nil { confirmedLocally = true }
        }
        early?.cancel()
        try Task.checkCancellation()
        let preview: @Sendable (ProviderTextPreview) async throws -> Void = { [weak self] value in
          try Task.checkCancellation()
          guard planAnchor == nil else { return }
          if let geometry = value.guidanceGeometry {
            await self?.previewStreamedGeometry(
              geometry, generation: current, expected: turnEvidence)
            return
          }
          try await self?.acceptTextPreview(value, generation: current)
        }
        self.setGuidanceStage(.provider, generation: current)
        let providerHistory = history.map { ChatLine(id: $0.id, role: $0.role, text: $0.text) }
        var reasoningInput = ReasoningTurnInput(
          messages: providerHistory, context: turnContext, image: turnImage, scene: activeScene,
          responsePolicy: turnPolicy)
        var attemptedRepair = false
        while !confirmedLocally {
          do {
            if let responseStream = self.responseStream {
              try await responseStream(reasoningInput, deliver, preview)
            } else if turnProviderMode == "ChatGPT via Codex" {
              let adapter = liveTurn ? self.warmGuidanceProvider
                : (lessonPreparation?.provider ?? CodexProvider())
              self.codex = adapter
              if liveTurn { await self.guidanceWarmTask?.value }
              if let lessonPreparation { try await lessonPreparation.wait() }
              try Task.checkCancellation()
              try await adapter.stream(
                executable: turnCodexPath, model: turnCodexModel, messages: reasoningInput.messages,
                context: reasoningInput.context,
                image: reasoningInput.image, scene: reasoningInput.scene, guidanceModel: guidanceModel,
                onRouting: { [weak self] selection in
                  await self?.acceptModelRouting(selection, generation: current, policy: policy)
                },
                onTiming: { [weak self] event in
                  await self?.acceptProviderTiming(event, generation: current)
                }, onUnit: deliver, onText: preview,
                responsePolicy: reasoningInput.responsePolicy,
                guidanceSessionID: liveTurn ? self.guidanceRuntime.id : nil,
                lessonPreparationID: lessonPreparation?.id)
            } else {
              try await self.provider.stream(
                configuration: config, key: key, messages: reasoningInput.messages,
                context: reasoningInput.context,
                image: reasoningInput.image,
                scene: reasoningInput.scene, onUnit: handler, onText: preview,
                responsePolicy: reasoningInput.responsePolicy)
            }
            break
          } catch {
            try Task.checkCancellation()
            if anchor != nil { break }
            guard !attemptedRepair, current == self.generation,
              turnProviderMode == "ChatGPT via Codex" || self.responseStream != nil,
              self.explanationPlaybackEnabled, self.scene == self.explanationCanonicalTip,
              let continuation = reasoningInput.repairing(error,
                admitted: self.committedSceneForTurn ? self.scene : nil)
            else { throw error }
            attemptedRepair = true
            reasoningInput = continuation
            self.record("explanation.repair")
          }
        }
        guard current == self.generation else { return }
        self.clearCheckingPreview()
        self.record("generation.completed")
        if liveTurn, self.guidanceRuntime.isDirty, !self.acceptedGuidanceTarget {
          self.busy = false
          self.guidanceRuntime.wait()
          if let id = self.guidanceRuntime.id { self.scheduleLiveGuidanceRefresh(sessionID: id) }
          return
        }
        if let required = policy.requiredVisual {
          guard self.committedSceneForTurn, let document = self.scene else {
            throw ProviderError.message(required.missingResultMessage)
          }
          let drawable = try await required.hasDrawable(in: document)
          try Task.checkCancellation()
          guard current == self.generation, self.scene == document else { throw CancellationError() }
          guard drawable else { throw ProviderError.message(required.missingResultMessage) }
        }
        if self.committedSceneForTurn {
          await self.attachDrawingReplay(generation: current)
          guard current == self.generation else { return }
        }
        if liveTurn {
          if !self.acceptedGuidanceTarget, let workflowToken,
            try self.resolveLiveGuidanceReply(
              token: workflowToken, previousPrompt: history.last?.text ?? text,
              alreadyRetried: recoveringMissingTarget, expectedEvidence: turnEvidence)
          { return }
          if !self.acceptedGuidanceTarget { self.scrollPreview.stop() }
          if self.guidanceSession.workflow?.phase == .modelReportedComplete {
            self.endActiveGuidanceRuntime()
          } else {
            self.guidanceRuntime.wait()
          }
        }
        if policy.route == .screenGuidance, !self.acceptedGuidanceTarget,
          let explanation = self.guidanceNarration
        {
          // If the screen is ambiguous or the task is complete, keep the model's
          // clarification visible. Successful guidance owns fixed target labels.
          self.onCursorResponseStarted?(current, false)
          _ = self.onCursorTextPreview?(
            current, ProviderTextPreview(unitID: 0, text: explanation, isComplete: true))
          self.speakNarration(explanation)
        }
        if let workflowToken, self.guidanceSession.owns(workflowToken) {
          try self.guidanceSession.finishTurn(
            token: workflowToken,
            fallbackSummary: String(
              (self.guidanceNarration ?? "A fresh screen check is needed.").prefix(480)))
          self.scheduleGuidanceLoadingCheck(token: workflowToken, generation: current)
        }
        if policy.route == .screenGuidance, !self.acceptedGuidanceTarget,
          self.guidanceSession.workflow?.phase != .loading
        {
          if !liveTurn { self.endGuidanceSceneObservation() }
        }
        self.busy = false
        if self.state != "Speaking" {
          self.state = self.presentingExplanation ? "Thinking" : "Ready"
        }
        self.updateBadge()
        await self.persistConversation()
      } catch {
        self.finishTurnFailure(error: error, generation: current, policy: policy)
      }
    }
  }

  private func acceptPictureStage(_ stage: PictureGenerationStage, generation: UInt64) {
    guard generation == self.generation, responsePolicy.route == .picture else { return }
    record("picture." + stage.rawValue)
  }

  private func acceptModelRouting(
    _ selection: CodexRoutingSelection, generation: UInt64, policy: ResponsePolicy
  ) {
    guard generation == self.generation, policy.route == .screenGuidance else { return }
    let modelName = String(selection.model.prefix(120))
    guidanceProviderStatus = "\(modelName) · \(selection.effort ?? "default") effort"
    record("guidance.model.\(selection.reason.rawValue)")
    if selection.reason == .terraUnavailableFallback {
      notice =
        "Terra is unavailable for images in this account. Using \(modelName) for this request."
    }
  }

  private func acceptProviderTiming(_ event: CodexTimingEvent, generation: UInt64) {
    guard generation == self.generation else { return }
    switch responsePolicy.route {
    case .screenGuidance: record("guidance.provider." + event.stage.rawValue)
    case .notebook: record("lesson.provider." + event.stage.rawValue)
    default: break
    }
  }

  /// Slow model output may only advance after one real, same-scope capture
  /// corroborates the old target. Never extend the original frame's timestamp.
  func acceptProviderUnit(
    _ unit: ProviderUnit, generation: UInt64, expectedEvidence: ScreenEvidenceIdentity?,
    guidanceBinding: ScreenGuidanceTurnBinding?, captureToken: UInt64
  ) async throws {
    try Task.checkCancellation()
    guard generation == self.generation else { throw CancellationError() }
    // Backpressure only another pointer destination. Keep status, input and
    // cancellation live. Recheck the original evidence below after any wait.
    if unit.type == "target", let stop = explanationStop, stop.context.generation == generation {
      let deadline = stop.earliest + 18
      while explanationStop?.context == stop.context {
        let now = ProcessInfo.processInfo.systemUptime
        guard generation == self.generation, stop.context.evidence.matches(evidence),
          !guidanceRuntime.hasHardChange else { throw CancellationError() }
        if now >= stop.earliest && currentGuidanceSpeech != stop.context { break }
        guard now < deadline else {
          throw ProviderError.message("The previous explanation is still playing. Recheck the screen to continue.")
        }
        try await Task.sleep(for: .milliseconds(40))
      }
      guard generation == self.generation else { throw CancellationError() }
    }
    let visualRefresh =
      guidanceRuntime.isActive && guidanceRuntime.isDirty
      && !guidanceRuntime.hasHardChange
    if visualRefresh, unit.type != "target" {
      // The model has not seen the newer scene. In particular, never attach
      // its progress/completion assessment to a locally corroborated target.
      record("guidance.live.visualPending.unitDeferred")
      return
    }
    if unit.type == "guidanceStatus", responsePolicy.route == .screenGuidance,
      let binding = guidanceBinding, binding.hasPresentedPrimary,
      let frame = evidence, ScreenEvidenceIdentity(binding.current).matches(frame),
      generation == self.generation, captureGate.permits(captureToken, cancelled: Task.isCancelled),
      expectedEvidence?.matches(frame) != true
        || ProcessInfo.processInfo.systemUptime - frame.capturedAt
          >= ScreenGuidancePolicy.admissionEvidenceAge
    {
      guard !guidanceStatusReceived, let assessment = unit.guidance,
        !assessment.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        assessment.summary.utf8.count <= 2_048
      else {
        throw ProviderError.message("Invalid or duplicate screen-guidance assessment.")
      }
      try requireGuidanceForeground(binding.source.foregroundPID)
      guidanceStatusReceived = true
      // This assessment still belongs to the model's earlier input frame. Do
      // not rebind it to a newer native-verified target or revoke that target.
      record("guidance.assessment.staleOmitted")
      return
    }
    guard unit.type == "target", responsePolicy.route == .screenGuidance,
      let binding = guidanceBinding, let payload = unit.target
    else {
      try accept(unit, generation: generation, expectedEvidence: expectedEvidence)
      return
    }
    setGuidanceStage(.target, generation: generation)
    let previous = ScreenEvidenceIdentity(binding.current)
    let request = activeGuidanceRequest
    let runtimeID = guidanceRuntime.id
    let hardEpoch = guidanceRuntime.hardEpoch
    var corroboratedEpoch = guidanceRuntime.checkedEpoch
    let stillOwned: @MainActor @Sendable () -> Bool = { [weak self] in
      guard let self else { return false }
      return generation == self.generation
        && self.captureGate.permits(captureToken, cancelled: Task.isCancelled)
        && previous.matches(self.evidence) && self.activeGuidanceRequest == request
        && self.guidanceRuntime.id == runtimeID
        && self.guidanceRuntime.hardEpoch == hardEpoch
        && !self.guidanceRuntime.hasHardChange
        && CursorCompanionPreferences.load().screenGuidanceEnabled
        && (request.map { ProcessInfo.processInfo.systemUptime < $0.expires } ?? true)
    }
    guard stillOwned() else { throw CancellationError() }
    try requireGuidanceForeground(binding.source.foregroundPID)
    let prepared: ProviderTarget
    do {
      prepared = try await binding.prepare(
        payload,
        refresh: {
          guard stillOwned() else { throw CancellationError() }
          self.record("guidance.lateTarget.refresh.started")
          corroboratedEpoch = self.guidanceRuntime.sceneEpoch
          let fresh = try await self.refreshGuidanceEvidence(binding.source)
          return fresh
        }, stillOwned: stillOwned, visualChangeRequiresRefresh: visualRefresh,
        supportsSecondary: !guidanceRuntime.isActive)
    } catch ScreenGuidanceTurnBinding.Decline.secondaryWouldRefreshPresentedPrimary {
      guard stillOwned() else { throw CancellationError() }
      try requireGuidanceForeground(binding.source.foregroundPID)
      record("guidance.secondary.deferred.awaitingUser")
      setGuidanceStage(.provider, generation: generation)
      return
    }
    guard stillOwned() else { throw CancellationError() }
    try requireGuidanceForeground(binding.source.foregroundPID)
    if visualRefresh {
      guard guidanceRuntime.acknowledgeVisual(through: corroboratedEpoch, hardEpoch: hardEpoch),
        !guidanceRuntime.isDirty
      else { throw CancellationError() }
      liveVisualRechecks = 0
    }
    if previous != ScreenEvidenceIdentity(binding.current) {
      evidence = binding.current
      if explicitManualEvidence == previous {
        explicitManualEvidence = ScreenEvidenceIdentity(binding.current)
      }
      record("guidance.lateTarget.refresh.verified")
    }
    var resolvedUnit = unit
    resolvedUnit.target = prepared
    try accept(
      resolvedUnit, generation: generation,
      expectedEvidence: ScreenEvidenceIdentity(binding.current))
    binding.recordPresentedTarget(prepared)
  }

  private func refreshGuidanceEvidence(_ source: ScreenEvidence) async throws -> ScreenEvidence {
    try Task.checkCancellation()
    try requireGuidanceForeground(source.foregroundPID)
    guard validateGuidanceRefreshScope?(source) ?? true else { throw CancellationError() }
    if let scopedGuidanceRefresh {
      let fresh = try await scopedGuidanceRefresh(source)
      try Task.checkCancellation()
      try requireGuidanceForeground(source.foregroundPID)
      guard validateGuidanceRefreshScope?(fresh) ?? true else { throw CancellationError() }
      return fresh
    }
    let screens = Dictionary(
      uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, CGRect)? in
        guard
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber
        else { return nil }
        return (number.uint32Value, screen.frame)
      })
    guard let display = screens[source.displayID], display.contains(source.screenRect) else {
      throw ProviderError.message("The selected screen changed. Ask for screen guidance again.")
    }
    // Exact original display/window/crop, regardless of the pointer's new display.
    // A region limits the recapture and omits application-wide AX enrichment.
    let fresh = try await capture.capture(
      displayID: source.displayID, foregroundPID: source.foregroundPID,
      foregroundName: source.foregroundName,
      region: source.windowID == nil && source.screenRect == display ? nil : source.screenRect,
      windowID: source.windowID, screens: screens, fastGuidance: guidanceRuntime.isActive,
      indexNavigation: guidanceRuntime.isActive && refreshHint?.route != nil)
    try Task.checkCancellation()
    try requireGuidanceForeground(source.foregroundPID)
    guard validateGuidanceRefreshScope?(fresh) ?? true else { throw CancellationError() }
    return fresh
  }

  private func requireGuidanceForeground(_ pid: pid_t) throws {
    guard pid > 0, guidanceForegroundPID() == pid else {
      throw ProviderError.message("The active app changed. Ask for screen guidance again.")
    }
  }

  /// Stop retires its generation. A new response needs a distinct generation
  /// before any of its cursor, narration or provider output can be admitted.
  @discardableResult func beginResponseGeneration(_ policy: ResponsePolicy) -> UInt64 {
    generation += 1
    configureResponseOutput(policy)
    return generation
  }

  /// Declare output ownership once for the current turn, independent of any
  /// retained document or previously selected sidebar destination.
  func configureResponseOutput(_ policy: ResponsePolicy) {
    cancelExplanationPlayback(stopSpeech: false)
    responsePolicy = policy
    committedSceneForTurn = false
    cursorFailureGeneration = nil
    guidanceTurnStage = nil
    setGuidanceStage(.prepare, generation: generation)
    outputSceneIncludesExistingNotebook = policy.includesExistingNotebook
    outputSceneBinding =
      policy.allowsNotebook
      ? NotebookTurnBinding(documentID: scene?.id, revision: scene?.revision) : nil
    scenePresentedForTurn = false
    explanationPlaybackEnabled = policy.allowsNotebook && !policy.includesExistingNotebook
    explanationCanonicalTip = scene
    if explanationPlaybackEnabled { explanationPlayback.begin(generation: generation) }
  }

  /// Keep a current guidance failure readable without turning it into chat,
  /// speech, notebook content, or a retry. Stale work cannot alter a newer turn.
  func finishTurnFailure(error: Error, generation: UInt64, policy: ResponsePolicy) {
    guard generation == self.generation else { return }
    clearCheckingPreview()
    clearFollowUps()
    if error is CancellationError, guidanceRuntime.isActive, guidanceRuntime.isDirty {
      busy = false
      record("guidance.live.obsoleteTurn")
      return
    }
    endActiveGuidanceRuntime()
    guidanceSpeechTask?.cancel()
    guidanceSpeechTask = nil
    currentGuidanceSpeech = nil
    pendingGuidanceMark = nil
    pendingGuidanceLayout = nil
    presentingGuidance = false
    guidanceSpeech.cancel(generation: generation)
    endGuidanceSceneObservation()
    cancelExplanationPlayback(stopSpeech: true)
    overlay.clear()
    activeGuidanceRequest = nil
    guidanceSession.pause()
    guidanceTurnToken = nil
    busy = false
    state = "Ready"
    updateBadge()
    let cancelled = error is CancellationError
    let showGuidanceFailure = policy.route == .screenGuidance && !cancelled
    let showCursorFailure = showGuidanceFailure || (policy.route == .picture && !cancelled)
    cursorFailureGeneration = showCursorFailure ? generation : nil
    if !cancelled { showError(error) }
    if showGuidanceFailure {
      record("guidance.failed.\((guidanceTurnStage ?? .prepare).rawValue)")
    }
    guidanceTurnStage = nil
    record(cancelled ? "turn.cancelled" : "turn.failed")
    if showCursorFailure {
      onCursorResponseStarted?(generation, false)
      guard generation == self.generation, cursorFailureGeneration == generation else { return }
      _ = onCursorTextPreview?(
        generation,
        ProviderTextPreview(
          unitID: 0, text: Self.cursorFailureText(error.localizedDescription, route: policy.route), isComplete: true))
    } else {
      onCursorCancelled?(generation)
    }
  }

  private func setGuidanceStage(_ stage: GuidanceTurnStage, generation: UInt64) {
    guard generation == self.generation, responsePolicy.route == .screenGuidance else { return }
    guidanceTurnStage = stage
    record("guidance.stage.\(stage.rawValue)")
  }

  private static func cursorFailureText(_ message: String, route: ResponsePolicy.Route) -> String {
    let fallback = route == .picture ? "Image generation could not finish. Try again." : "Screen guidance could not continue. Try again."
    let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
    var result = ""
    var count = 0
    var bytes = 0
    for character in message {
      let part = String(character)
      guard count < 240, bytes + part.utf8.count <= 1_021 else {
        return result.isEmpty ? fallback : result + "…"
      }
      result.append(character)
      count += 1
      bytes += part.utf8.count
    }
    return result.isEmpty ? fallback : result
  }

  /// A deliberately selected capture defines scope, not indefinitely current
  /// pixels. Refresh that same scope before the model receives this request.
  func prepareSelectedGuidanceEvidence(
    _ selectedFrame: ScreenEvidenceIdentity, generation: UInt64, captureToken: UInt64,
    refresh: (@MainActor (ScreenEvidence) async throws -> ScreenEvidence)? = nil,
    selectedScope: ScreenGuidanceCaptureScope? = nil
  ) async throws -> ScreenEvidence {
    try Task.checkCancellation()
    let request = activeGuidanceRequest
    let ownsRequest: @MainActor () -> Bool = { [weak self] in
      guard let selectedScope else { return true }
      guard let self, let request, request.selectedScope == selectedScope else { return false }
      return self.activeGuidanceRequest == request && request.expires.isFinite
        && ProcessInfo.processInfo.systemUptime < request.expires
    }
    guard ownsRequest(), generation == self.generation,
      captureGate.permits(captureToken, cancelled: Task.isCancelled),
      explicitManualEvidence == selectedFrame, let source = evidence, selectedFrame.matches(source),
      screenGuidanceEnabled(),
      selectedScope.map(ownsSelectedGuidanceScope) ?? true
    else { throw CancellationError() }
    let selectionID = selectedCaptureSelectionID
    try monitorGuidanceScene(
      generation: generation, foregroundPID: selectedFrame.foregroundPID,
      sourceRect: selectedFrame.screenRect)
    guard let scope = guidanceSceneScope else { throw CancellationError() }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    if let prepare = onPrepareScreenGuidance {
      try await prepare(generation, selectedFrame.foregroundPID)
    } else if NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID {
      throw ProviderError.message("Switch to the app you want help with, then ask again.")
    }
    try Task.checkCancellation()
    guard generation == self.generation,
      captureGate.permits(captureToken, cancelled: Task.isCancelled),
      explicitManualEvidence == selectedFrame, selectedFrame.matches(evidence),
      guidanceSceneScope == scope, screenGuidanceEnabled(), ownsRequest(),
      selectedCaptureSelectionID == selectionID,
      selectedScope.map(ownsSelectedGuidanceScope) ?? true
    else { throw CancellationError() }
    try requireGuidanceForeground(selectedFrame.foregroundPID)
    setGuidanceStage(.capture, generation: generation)
    record("guidance.selectedCapture.refresh.started")
    let stillOwned: @MainActor () -> Bool = { [weak self] in
      guard let self else { return false }
      return generation == self.generation
        && self.captureGate.permits(captureToken, cancelled: Task.isCancelled)
        && self.explicitManualEvidence == selectedFrame && selectedFrame.matches(self.evidence)
        && self.guidanceSceneScope == scope && ownsRequest()
        && self.selectedCaptureSelectionID == selectionID
        && (selectedScope.map(self.ownsSelectedGuidanceScope) ?? true)
        && self.screenGuidanceEnabled()
    }
    let fresh = try await SelectedGuidanceEvidenceRefresh.capture(
      original: source,
      refresh: refresh ?? scopedGuidanceRefresh ?? { [self] original in
        try await refreshGuidanceEvidence(original)
      },
      stillOwned: stillOwned)
    try Task.checkCancellation()
    try requireGuidanceForeground(selectedFrame.foregroundPID)
    guard stillOwned(), captureGate.permits(captureToken, cancelled: Task.isCancelled) else {
      throw CancellationError()
    }
    // A refresh replaces pixels, not the user's selection authorization.
    explicitManualEvidence = ScreenEvidenceIdentity(fresh)
    evidence = fresh
    record("guidance.selectedCapture.refresh.accepted")
    return fresh
  }

  /// Capture only the current active screen for this explicit guidance turn.
  /// Selected file/memory context stays in the UI and is never part of this payload.
  private func prepareAutomaticGuidanceEvidence(
    request: ScreenGuidanceRequest, generation: UInt64, captureToken: UInt64,
    expectedForegroundPID: pid_t?, retainedScope: ScreenEvidenceIdentity?,
    preparedText: GuidanceNavigationText?
  ) async throws -> ScreenEvidence {
    guard let acquire = automaticGuidanceCapture else {
      return try await captureGuidanceEvidence(
        request: request, generation: generation, captureToken: captureToken,
        expectedForegroundPID: expectedForegroundPID, retainedScope: retainedScope,
        preparedText: preparedText)
    }
    // A supplied acquisition transaction cannot publish after Stop, a replaced
    // turn, a removed context, or a disabled guidance preference.
    let owns: @MainActor () -> Bool = { [weak self] in
      guard let self else { return false }
      return request.selectedScope == nil && generation == self.generation
        && self.activeGuidanceRequest == request && request.expires.isFinite
        && ProcessInfo.processInfo.systemUptime < request.expires
        && self.screenGuidanceEnabled()
        && self.captureGate.permits(captureToken, cancelled: Task.isCancelled)
    }
    try Task.checkCancellation()
    guard owns() else { throw CancellationError() }
    let started = ProcessInfo.processInfo.systemUptime
    let precedingFrameID = evidence?.frameID
    let expectedPID = expectedForegroundPID ?? guidanceForegroundPID()
    setGuidanceStage(.capture, generation: generation)
    record("guidance.capture.started")
    var frame = try await acquire(request, generation, captureToken, expectedForegroundPID)
    try Task.checkCancellation()
    guard owns() else { throw CancellationError() }
    let now = ProcessInfo.processInfo.systemUptime
    let age = now - frame.capturedAt
    let rect = frame.screenRect
    guard frame.frameID != precedingFrameID, frame.displayID > 0,
      frame.windowID == nil, frame.capturedWindowBounds == nil,
      frame.foregroundPID > 0, frame.foregroundPID == expectedPID,
      guidanceForegroundPID() == frame.foregroundPID,
      frame.capturedAt.isFinite, frame.capturedAt >= started,
      age.isFinite, age >= 0, age < ScreenGuidancePolicy.admissionEvidenceAge,
      rect.origin.x.isFinite, rect.origin.y.isFinite,
      abs(rect.origin.x) <= 10_000_000, abs(rect.origin.y) <= 10_000_000,
      rect.size.width.isFinite, rect.size.height.isFinite,
      rect.size.width > 0, rect.size.height > 0,
      rect.size.width <= 100_000, rect.size.height <= 100_000,
      rect.maxX.isFinite, rect.maxY.isFinite
    else {
      throw ProviderError.message("A fresh screen capture is required before screen guidance.")
    }
    let size = try ScreenImageGeometry.trustedEncodedPixelSize(frame.image)
    guard frame.imageWidth > 0, frame.imageHeight > 0,
      frame.imageWidth == Int(size.width), frame.imageHeight == Int(size.height)
    else { throw ProviderError.message("The current screenshot could not be verified. Ask again.") }
    if let preparedText, preparedText.matches(frame.image, width: frame.imageWidth, height: frame.imageHeight) {
      frame.navigationText = preparedText
      record("guidance.hold.textReused")
    }
    explicitManualEvidence = nil
    selectedCaptureSelectionID = nil
    evidence = frame
    if guidanceRuntime.isActive {
      try monitorGuidanceScene(
        generation: generation, foregroundPID: frame.foregroundPID,
        sourceRect: frame.screenRect, displayID: frame.displayID)
    }
    if selectedContext.isEmpty { contextTitle = "Screen: \(frame.foregroundName)" }
    record("guidance.capture.accepted")
    return frame
  }

  private func captureGuidanceEvidence(
    request: ScreenGuidanceRequest, generation: UInt64, captureToken: UInt64,
    expectedForegroundPID: pid_t?, retainedScope: ScreenEvidenceIdentity?,
    preparedText: GuidanceNavigationText?
  ) async throws -> ScreenEvidence {
    try Task.checkCancellation()
    guard request.selectedScope == nil, generation == self.generation,
      activeGuidanceRequest == request,
      request.expires.isFinite, ProcessInfo.processInfo.systemUptime < request.expires,
      CursorCompanionPreferences.load().screenGuidanceEnabled,
      captureGate.permits(captureToken, cancelled: Task.isCancelled)
    else { throw CancellationError() }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let initialForeground = NSWorkspace.shared.frontmostApplication?.processIdentifier
    if let expectedForegroundPID, initialForeground != expectedForegroundPID {
      throw ProviderError.message("The active app changed. Ask for screen guidance again.")
    }
    let intendedPID = initialForeground == ownPID ? lastExternalPID : (initialForeground ?? 0)
    // Choose the source once before preparation can yield. A later pointer
    // movement cannot silently move this request to another display.
    let screens = Dictionary(
      uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, CGRect)? in
        guard
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber
        else { return nil }
        return (number.uint32Value, screen.frame)
      })
    let pointer = NSEvent.mouseLocation
    guard
      let displayID = retainedScope?.displayID ?? screens.first(where: { $0.value.contains(pointer) })?.key
        ?? selectedDisplay.flatMap({ screens[$0] == nil ? nil : $0 }),
      let sourceRect = screens[displayID],
      retainedScope.map({ $0.screenRect == sourceRect && $0.windowID == nil }) ?? true
    else { throw ProviderError.message("No active display is available for screen guidance.") }
    try monitorGuidanceScene(
      generation: generation, foregroundPID: intendedPID, sourceRect: sourceRect,
      displayID: displayID)
    if let prepare = onPrepareScreenGuidance, intendedPID > 0, intendedPID != ownPID {
      try await prepare(generation, intendedPID)
      try Task.checkCancellation()
      guard generation == self.generation, activeGuidanceRequest == request,
        captureGate.permits(captureToken, cancelled: Task.isCancelled)
      else { throw CancellationError() }
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == intendedPID else {
        throw ProviderError.message("The active app changed. Ask for screen guidance again.")
      }
    } else if initialForeground == ownPID {
      throw ProviderError.message("Switch to the app you want help with, then ask again.")
    }
    let foreground = NSWorkspace.shared.frontmostApplication
    let previous = NSRunningApplication(processIdentifier: lastExternalPID)
    let app = foreground?.processIdentifier == ownPID ? previous : (foreground ?? previous)
    let foregroundPID = app?.processIdentifier == ownPID ? 0 : (app?.processIdentifier ?? 0)
    guard expectedForegroundPID == nil || expectedForegroundPID == foregroundPID else {
      throw ProviderError.message("The active app changed. Ask for screen guidance again.")
    }
    setGuidanceStage(.capture, generation: generation)
    record("guidance.capture.started")
    let frame = try await capture.capture(
      displayID: displayID, foregroundPID: foregroundPID,
      foregroundName: foregroundPID == 0 ? "Desktop" : (app?.localizedName ?? "Application"),
      screens: screens, fastGuidance: guidanceRuntime.isActive,
      indexNavigation: guidanceRuntime.isActive && (refreshHint?.route != nil
        || (request.step == 0 && GuidanceFirstNavigation.supports(VoiceGoal.core(request.prompt, partial: false)))),
      preparedText: preparedText)
    if let preparedText, frame.navigationText != nil,
      preparedText.matches(frame.image, width: frame.imageWidth, height: frame.imageHeight)
    {
      record("guidance.hold.textReused")
    }
    try Task.checkCancellation()
    guard generation == self.generation, activeGuidanceRequest == request,
      ProcessInfo.processInfo.systemUptime < request.expires,
      CursorCompanionPreferences.load().screenGuidanceEnabled,
      captureGate.permits(captureToken, cancelled: Task.isCancelled)
    else { throw CancellationError() }
    guard frame.displayID == displayID else {
      throw ProviderError.message("The active display changed. Ask for screen guidance again.")
    }
    let currentForeground = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let currentExternal = currentForeground == ownPID ? lastExternalPID : currentForeground
    guard foregroundPID == 0 || currentExternal == foregroundPID else {
      throw ProviderError.message("The active app changed. Ask for screen guidance again.")
    }
    explicitManualEvidence = nil
    selectedCaptureSelectionID = nil
    evidence = frame
    if selectedContext.isEmpty { contextTitle = "Screen: \(frame.foregroundName)" }
    record("guidance.capture.accepted")
    return frame
  }

  /// Active request metadata only. This never captures pixels or expands a
  /// selected region/window. Arm before the first preparation/capture await.
  func monitorGuidanceScene(
    generation: UInt64, foregroundPID: pid_t, sourceRect: CGRect,
    displayID: CGDirectDisplayID? = nil
  ) throws {
    guard generation == self.generation, responsePolicy.route == .screenGuidance,
      busy, foregroundPID != ProcessInfo.processInfo.processIdentifier
    else { throw CancellationError() }
    endGuidanceSceneObservation()
    let proposedScope =
      guidanceRuntime.isActive
      ? GuidanceSceneScope(
        leaseID: UUID(), generation: generation,
        foregroundPID: foregroundPID, sourceRect: sourceRect)
      : guidanceSceneObserver.arm(
        generation: generation, foregroundPID: foregroundPID, sourceRect: sourceRect)
    guard let scope = proposedScope else {
      throw ProviderError.message(
        "Screen-change observation is unavailable for this guidance request. Recheck the selected app and screen."
      )
    }
    guidanceSceneScope = scope
    if guidanceRuntime.isActive {
      startLiveGuidanceObservation(
        foregroundPID: foregroundPID, sourceRect: sourceRect, displayID: displayID)
    }
    let deadline =
      activeGuidanceRequest?.expires
      ?? ProcessInfo.processInfo.systemUptime + ScreenGuidancePolicy.maximumRequestLifetime
    let delay = max(
      0,
      min(
        ScreenGuidancePolicy.maximumRequestLifetime,
        deadline - ProcessInfo.processInfo.systemUptime))
    guidanceSceneExpiryTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, self.guidanceSceneScope == scope else { return }
      self.guidanceSceneDidChange(scope: scope, reason: .expired)
    }
  }

  /// A scene change revokes old inference and marks, while semantic progress
  /// remains resumable. No event is interpreted as successful user action.
  func guidanceSceneDidChange(scope: GuidanceSceneScope, reason: GuidanceSceneChange) {
    guard scope == guidanceSceneScope, scope.generation == generation,
      responsePolicy.route == .screenGuidance
    else { return }
    if guidanceRuntime.isActive {
      if reason == .expired {
        stop()
        notice = "Guidance screen tracking expired. Resume for a fresh screen check."
      } else {
        receiveLiveGuidanceDirty(reason: reason.rawValue)
      }
      return
    }
    let selectedCaptureChanged = explicitManualEvidence != nil
    stop()
    invalidatedManualGuidanceScope = selectedCaptureChanged
    explicitManualEvidence = nil
    selectedCaptureSelectionID = nil
    evidence = nil
    if selectedContext.isEmpty {
      contextTitle = selectedCaptureChanged ? "Screen context changed — recapture or remove" : ""
    }
    overlay.clear()
    if selectedCaptureChanged {
      notice =
        "The selected screen context changed. Recapture it or remove screen context to continue."
    } else {
      switch reason {
      case .scroll: notice = "The screen scrolled. Recheck guidance using a fresh screen."
      case .foregroundChanged:
        notice = "The active app changed. Resume guidance for a fresh screen check."
      case .expired: notice = "Guidance screen tracking expired. Resume for a fresh screen check."
      case .displayChanged:
        notice = "The display arrangement changed. Recheck guidance using a fresh screen."
      }
    }
    record("guidance.scene.invalidated.\(reason.rawValue)")
  }

  private func endGuidanceSceneObservation() {
    guidanceSceneExpiryTask?.cancel()
    guidanceSceneExpiryTask = nil
    guidanceSceneScope = nil
    guidanceSceneObserver.disarm()
  }

  /// An explicit UI interaction arms this run. The persisted feature flag is
  /// availability, not permission to capture after launch or restore.
  func setGuidanceModeArmed(_ armed: Bool) {
    guidanceModeArmed = armed
    if !armed { stop() }
    else if observesGuidanceSceneChanges && screenGuidanceEnabled() {
      // Prepare the account and model catalog only. No capture or inference.
      prepareLiveGuidanceProvider()
    }
    notice =
      armed
      ? "Screen guidance armed. Hold Control + Option to start; Escape stops the active guide."
      : "Active screen guidance stopped."
  }

  var activeGuidanceStatus: String? {
    guard guidanceModeArmed else { return nil }
    switch guidanceRuntime.phase {
    case .inactive: return "Guidance armed"
    case .listening: return "Listening"
    case .checking: return "Checking the screen"
    case .settling: return "Screen changed — checking"
    case .awaitingUser: return "Guiding · watching for your next step"
    }
  }

  /// Suspension revokes all guide work, including an already-submitted turn.
  /// A stored workflow remains resumable but has no live observation authority.
  func suspendGuidance() {
    stop()
    guidanceModeArmed = false
    record("guidance.live.suspended")
  }

  func prepareLiveGuidanceProvider(forVoice: Bool = false) {
    guard providerMode == "ChatGPT via Codex", responseStream == nil, guidanceWarmTask == nil
    else { return }
    let id = guidanceRuntime.id ?? preparedGuidanceID ?? UUID()
    if guidanceRuntime.id == nil { preparedGuidanceID = id }
    let executable = codexPath
    let model = codexModel
    let preference = guidanceModelPreference
    let adapter = warmGuidanceProvider
    guidanceWarmTask = Task { [weak self] in
      guard let self else { return }
      do {
        if forVoice {
          try await adapter.prepareVoiceSession(executable: executable, sessionID: id)
        } else {
          try await adapter.prepareGuidanceSession(
            executable: executable, model: model, guidanceModel: preference, sessionID: id)
        }
        guard !Task.isCancelled else { return }
        self.record("guidance.provider.prepared")
      } catch {
        guard !Task.isCancelled else { return }
        self.record("guidance.provider.preparationUnavailable")
      }
    }
  }

  private func endActiveGuidanceRuntime(preservingPrewarm: Bool = false) {
    let oldID = guidanceRuntime.id ?? (preservingPrewarm ? nil : preparedGuidanceID)
    // Revoke synchronously before any actor/process cleanup can suspend.
    guidanceRuntime.stop()
    postClickGeneration = nil
    delayedPageScope = nil
    editSource = nil
    editQuietUntil = 0
    refreshHint = nil
    motionSource = nil
    scrollPreview.stop()
    liveVisualProofTask?.cancel()
    liveVisualProofTask = nil
    displayedGuidanceMark = nil
    guidanceRefreshTask?.cancel()
    guidanceRefreshTask = nil
    liveObservationScope = nil
    liveObservationTask?.cancel()
    liveObservationTask = nil
    liveObserver.stop()
    liveObservationSequence = 0
    if !preservingPrewarm {
      guidanceWarmTask?.cancel()
      guidanceWarmTask = nil
      preparedGuidanceID = nil
    }
    if let oldID {
      let adapter = warmGuidanceProvider
      Task { await adapter.endGuidanceSession(id: oldID) }
    }
  }

  private func startLiveGuidanceObservation(
    foregroundPID: pid_t, sourceRect: CGRect, displayID requestedDisplayID: CGDirectDisplayID? = nil
  ) {
    guard let sessionID = guidanceRuntime.id else { return }
    let screenID =
      NSScreen.screens.first(where: { $0.frame.intersects(sourceRect) })?
      .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    let displayID =
      requestedDisplayID ?? activeGuidanceRequest?.selectedScope?.displayID
      ?? selectedDisplay ?? screenID ?? CGMainDisplayID()
    let windowID = activeGuidanceRequest?.selectedScope?.windowID
    if let current = liveObservationScope, current.foregroundPID == foregroundPID,
      current.displayID == displayID, current.sourceRect == sourceRect,
      current.windowID == windowID
    {
      return
    }
    scrollPreview.stop()
    liveObservationTask?.cancel()
    liveObserver.stop()
    liveObservationSequence = 0
    do {
      let scope = try GuidanceObservationScope(
        leaseID: UUID(), generation: liveRuntimeSerial, foregroundPID: foregroundPID,
        displayID: displayID, sourceRect: sourceRect, windowID: windowID)
      liveObservationScope = scope
      liveObservationTask = Task { @MainActor [weak self] in
        guard let self, !Task.isCancelled, self.guidanceRuntime.id == sessionID,
          self.liveObservationScope == scope
        else { throw CancellationError() }
        try await self.liveObserver.start(scope: scope)
        guard self.guidanceRuntime.id == sessionID, self.liveObservationScope == scope,
          !Task.isCancelled
        else { throw CancellationError() }
        self.record("guidance.live.observationReady")
      }
    } catch {
      liveObservationScope = nil
      liveObservationTask = Task { throw error }
    }
  }

  private func awaitLiveGuidanceObservation(generation: UInt64) async throws {
    guard let id = guidanceRuntime.id, let task = liveObservationTask else {
      throw ProviderError.message("Active screen observation could not start. Recheck guidance.")
    }
    try await task.value
    try Task.checkCancellation()
    guard self.generation == generation, guidanceRuntime.id == id,
      !guidanceRuntime.isDirty
    else { throw CancellationError() }
  }

  func receiveGuidanceObservation(
    scope: GuidanceObservationScope, event: GuidanceObservationEvent
  ) {
    guard liveObservationScope == scope, guidanceRuntime.isActive,
      event.sequence > liveObservationSequence
    else { return }
    liveObservationSequence = event.sequence
    // Once the old interaction has been revoked, additional edits only
    // extend the quiet interval. Avoid resetting the cursor for every key.
    if editSource != nil, guidanceRuntime.hasHardChange, activeGuidanceRequest == nil,
      !busy, !listening, event.reason == .typing || event.reason == .visualChange
    {
      if event.reason == .typing { editQuietUntil = ProcessInfo.processInfo.systemUptime + 0.55 }
      liveEventSequence &+= 1
      if let id = guidanceRuntime.id {
        guidanceRuntime.change(
          sessionID: id, sequence: liveEventSequence, at: ProcessInfo.processInfo.systemUptime,
          visualOnly: event.reason == .visualChange)
        scheduleLiveGuidanceRefresh(sessionID: id)
      }
      return
    }
    // A drag, keyboard scroll or reflow can move the same control without
    // sending a wheel event. The detector already owns the triggering frame.
    if event.reason.tracksMotion, scrollPreview.scope == nil,
      let session = guidanceRuntime.id, let mark = displayedGuidanceMark,
      let request = mark.request, mark.generation == generation,
      ScreenEvidenceIdentity(mark.evidence).matches(evidence),
      hasGuidanceInteractionHandoff?() != true, !guidanceRuntime.hasHardChange
    {
      motionSource = (mark.target, mark.evidence,
        min(request.expires, mark.evidence.capturedAt + ScreenGuidancePolicy.markedTargetLifetime))
      scrollPreview.begin(
        scope: scope, target: mark.target, evidence: mark.evidence,
        after: event.reason == .visualChange
          ? liveObserver.latestFrame?.contentTime ?? event.timestamp : event.timestamp,
        expires: min(request.expires, mark.evidence.capturedAt + ScreenGuidancePolicy.markedTargetLifetime)
      ) { [weak self] in
        guard let self else { return false }
        return self.guidanceRuntime.id == session && self.liveObservationScope == scope
          && self.guidanceModeArmed && self.guidanceForegroundPID() == scope.foregroundPID
      }
    }
    if event.reason == .foregroundChanged
      || (scope.windowID != nil && [.windowChanged, .geometryChanged].contains(event.reason))
    {
      liveObservationScope = nil
      liveObservationTask?.cancel()
      liveObservationTask = nil
    }
    switch event.reason {
    case .suspended, .unavailable:
      suspendGuidance()
      notice = "Screen observation stopped. Re-enable guidance when the screen is available."
      return
    default: break
    }
    // An independent-window stream ends on motion. Retire its old marks
    // before trying to bind a new capture of that exact whole window.
    if event.reason == .geometryChanged, scope.windowID != nil,
      hasGuidanceInteractionHandoff?() != true, followSelectedWindowTranslation()
    {
      return
    }
    // Explicitly selected bounds never widen or follow another app/window.
    if guidanceRuntime.selectedScope != nil,
      [.foregroundChanged, .windowChanged, .geometryChanged].contains(event.reason),
      hasGuidanceInteractionHandoff?() != true
    {
      stop()
      invalidatedManualGuidanceScope = true
      notice = "The selected window or area changed. Choose its scope again to resume guidance."
      return
    }
    receiveLiveGuidanceDirty(reason: event.reason.rawValue)
  }

  /// The next normal capture can corroborate a passive marker while the model
  /// reasons. Never delay inference or transfer an interaction lease.
  private func bridgeGuidanceMotion(with fresh: ScreenEvidence) {
    guard let source = motionSource, let scope = liveObservationScope,
      let session = guidanceRuntime.id, !guidanceRuntime.isDirty,
      ProcessInfo.processInfo.systemUptime < source.expires
    else { return }
    motionSource = nil
    let owner = generation
    let epoch = guidanceRuntime.sceneEpoch
    Task { [weak self] in
      let preview = await Task.detached(priority: .userInitiated) {
        try? ScreenTargetFreshness.motionPreview(
          target: source.target, original: source.evidence, refreshed: fresh)
      }.value
      guard let self, let preview, self.generation == owner, self.busy,
        self.guidanceRuntime.id == session, self.guidanceRuntime.sceneEpoch == epoch,
        self.liveObservationScope == scope, self.guidanceModeArmed, self.screenGuidanceEnabled(),
        self.guidanceForegroundPID() == fresh.foregroundPID, !self.acceptedGuidanceTarget,
        ScreenEvidenceIdentity(fresh).matches(self.evidence),
        ProcessInfo.processInfo.systemUptime < min(source.expires, fresh.capturedAt + 6)
      else { return }
      self.scrollPreview.showCorroborated(
        preview, in: fresh, expires: min(source.expires, fresh.capturedAt + 6))
    }
  }

  var translatedTargetVisible: @MainActor (GuidanceWindowSource, CGRect) -> Bool = { source, rect in
    GuidanceWindowVisibility.nativePermits(
      source: source, targetRect: rect, passiveWindowIDs: GuidanceSelectedWindowCheck.passiveWindowIDs)
  }

  var selectedWindowLocation: @MainActor (ScreenEvidence) -> (display: CGRect, bounds: CGRect)? = {
    frame in
    guard let display = NSScreen.screens.first(where: {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        == frame.displayID
    })?.frame, let bounds = GuidanceWindowVisibility.translatedBounds(original: frame, display: display)
    else { return nil }
    return (display, bounds)
  }

  private func followSelectedWindowTranslation() -> Bool {
    guard !listening, let session = guidanceRuntime.id,
      let scope = guidanceRuntime.selectedScope, let window = scope.windowID,
      ownsSelectedGuidanceScope(scope), let original = evidence,
      guidanceForegroundPID() == scope.foregroundPID,
      original.capturedWindowBounds == original.screenRect
    else { return false }

    guidanceRefreshTask?.cancel()
    cancelActiveTurn(preservingLiveGuidance: true)
    guidanceSession.pause()
    let owner = generation
    let token = captureGate.generation
    let deadline = ContinuousClock.now + .seconds(12)
    guidanceRefreshTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let current: @MainActor @Sendable () -> Bool = {
        !Task.isCancelled && self.generation == owner && self.guidanceRuntime.id == session
          && self.guidanceRuntime.selectedScope == scope
      }
      @MainActor func failClosed() {
        guard current() else { return }
        self.stop()
        self.invalidatedManualGuidanceScope = true
        self.notice = "The selected window could not be verified. Choose it again to resume guidance."
      }
      let readLocation: @MainActor @Sendable () -> (display: CGRect, bounds: CGRect)? = {
        guard current(), self.guidanceModeArmed, self.screenGuidanceEnabled(),
          self.captureGate.permits(token, cancelled: Task.isCancelled),
          self.ownsSelectedGuidanceScope(scope),
          self.guidanceForegroundPID() == scope.foregroundPID,
          self.validateGuidanceRefreshScope?(original) ?? true
        else { return nil }
        guard let current = self.selectedWindowLocation(original),
          current.display.contains(current.bounds), current.bounds.size == original.screenRect.size
        else { return nil }
        return current
      }
      // AX can report movement before WindowServer publishes the new bounds.
      // Keep the old interaction revoked throughout this short metadata race.
      var initial = readLocation()
      for _ in 0..<10 {
        if let initial, initial.bounds != original.screenRect { break }
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        initial = readLocation()
      }
      guard let initial, initial.bounds != original.screenRect else {
        failClosed()
        return
      }
      let display = initial.display
      let moved = initial.bounds
      let location: @MainActor @Sendable () -> CGRect? = {
        guard let current = readLocation(), current.display == display else { return nil }
        return current.bounds
      }
      if let source = self.motionSource,
        ScreenEvidenceIdentity(source.evidence).matches(original)
      {
        self.scrollPreview.followWindow(
          target: source.target, original: original, display: display,
          expires: min(source.expires, ProcessInfo.processInfo.systemUptime + 12),
          location: location, visible: self.translatedTargetVisible)
      }
      var previous = moved
      while current(), ContinuousClock.now < deadline {
        do {
          try await Task.sleep(for: .milliseconds(140))
          guard let bounds = location() else { break }
          let dragging = self.observesGuidanceSceneChanges && (NSEvent.pressedMouseButtons & 1) != 0
          if previous != bounds || dragging {
            previous = bounds
            continue
          }
          // No display fallback, no crop expansion, no reuse of old pixels.
          let fresh: ScreenEvidence
          if let refresh = self.scopedGuidanceRefresh {
            fresh = try await refresh(original)
          } else {
            fresh = try await self.capture.capture(
              displayID: scope.displayID, foregroundPID: scope.foregroundPID,
              foregroundName: original.foregroundName, windowID: window,
              screens: [scope.displayID: display], fastGuidance: true)
          }
          guard let verified = location() else { break }
          if verified != bounds {
            previous = verified
            continue
          }
          guard self.validateGuidanceRefreshScope?(fresh) ?? true,
            self.guidanceRuntime.followTranslation(
              from: original, to: fresh, verifiedBounds: verified)
          else { break }
          self.explicitManualEvidence = ScreenEvidenceIdentity(fresh)
          self.evidence = fresh
          self.guidanceRefreshTask = nil
          self.record("guidance.live.windowTranslated")
          self.receiveLiveGuidanceDirty(reason: "windowTranslated")
          return
        } catch { break }
      }
      failClosed()
    }
    return true
  }

  func guidanceMarkExpired(generation: UInt64) {
    guard generation == self.generation, guidanceRuntime.isActive else { return }
    // Expiry is neither user progress nor a changed scene. Refresh the mark
    // only inside its existing request deadline and capture scope. In particular
    // a moved mouse must never redirect an idle renewal to another display.
    // A hard change already owns a replacement check. An in-flight visual
    // proof could only restore the expired lease, so supersede it here.
    guard !guidanceRuntime.hasHardChange, !listening else { return }
    guard guidanceModeArmed, screenGuidanceEnabled(), let request = activeGuidanceRequest,
      let frame = evidence, guidanceForegroundPID() == frame.foregroundPID,
      request.selectedScope.map(ownsSelectedGuidanceScope) ?? true,
      ProcessInfo.processInfo.systemUptime < request.expires,
      ScreenGuidancePolicy.permitsContinuation(step: request.step),
      let workflow = guidanceSession.workflow, workflow.actions.count < GuidanceWorkflow.maximumActions,
      workflow.checks.count < GuidanceWorkflow.maximumChecks
    else {
      stop()
      notice = "The guidance mark expired. Resume on the intended screen for a fresh check."
      return
    }
    let next = ScreenGuidanceRequest(
      id: request.id, prompt: request.prompt, step: request.step + 1, expires: request.expires,
      speakAloud: request.speakAloud, selectedScope: request.selectedScope)
    record("guidance.mark.freshCheck")
    send(
      textOverride: """
        Inspect the fresh capture. The previous mark expired. User progress is unknown.
        If the same step is still needed, mark it again. Otherwise continue from what is visible.
        Original goal: \(request.prompt)
        """,
      voiceOnly: true, speakAloud: request.speakAloud, guidanceRequest: next,
      expectedGuidanceForegroundPID: frame.foregroundPID, transcriptText: "Refresh guide",
      continuingWorkflow: true, retainedFrameScope: ScreenEvidenceIdentity(frame))
  }

  /// A release during visual validation cannot authenticate a click. It can
  /// ask the same armed session to inspect its original area once more.
  func recheckPendingGuidanceRelease(
    generation owner: UInt64, request: ScreenGuidanceRequest, frame: ScreenEvidenceIdentity
  ) {
    guard guidanceModeArmed, guidanceRuntime.isActive, screenGuidanceEnabled(),
      owner == generation, activeGuidanceRequest == request, frame.matches(evidence),
      guidanceForegroundPID() == frame.foregroundPID,
      request.selectedScope.map(ownsSelectedGuidanceScope) ?? true
    else { return }
    delayedPageScope = frame
    record("guidance.navigation.unverifiedRelease")
    receiveLiveGuidanceDirty(reason: "visualTargetChanged")
  }

  private func receiveLiveGuidanceDirty(reason: String) {
    clearCheckingPreview()
    guard let id = guidanceRuntime.id else { return }
    let change = GuidanceObservationEvent.Reason(rawValue: reason)
    // A navigation can start well after mouse-up. The first capture may still
    // show the old button. Retire that inference before it can repeat the opener.
    let latePage = change == .visualChange && busy && !acceptedGuidanceTarget
      && postClickGeneration == generation
    if latePage {
      postClickGeneration = nil
      delayedPageScope = evidence.map(ScreenEvidenceIdentity.init)
      record("guidance.navigation.lateChange")
    }
    let isEdit = change == .typing
    if let mark = displayedGuidanceMark, mark.target.awaitUser == true,
      isEdit || change == .focusChanged || change == .layoutChanged || reason == "visualTargetChanged"
    {
      editSource = ScreenEvidenceIdentity(mark.evidence)
    }
    if let change, [.foregroundChanged, .windowChanged, .geometryChanged, .scroll].contains(change) {
      delayedPageScope = nil
      liveObserver.watchEntry(nil)
      editSource = nil
      editQuietUntil = 0
    }
    if isEdit || (editSource != nil && (change == .focusChanged || reason == "visualTargetChanged")) {
      editQuietUntil = ProcessInfo.processInfo.systemUptime + 0.55
    }
    let moving = GuidanceObservationEvent.Reason(rawValue: reason)?.tracksMotion == true
      || reason == "visualTargetChanged" || reason == "windowTranslated"
    if !moving { motionSource = nil }
    let keepScrollPreview = scrollPreview.scope != nil && moving
    if !keepScrollPreview { scrollPreview.stop() }
    liveEventSequence &+= 1
    guard
      guidanceRuntime.change(
        sessionID: id, sequence: liveEventSequence, at: ProcessInfo.processInfo.systemUptime,
        visualOnly: change == .visualChange && !latePage)
    else { return }
    if reason == GuidanceObservationEvent.Reason.visualChange.rawValue,
      !guidanceRuntime.hasHardChange
    {
      record("guidance.live.visualPending")
      if displayedGuidanceMark != nil {
        overlay.setGuidanceVisibilitySuspended(true)
        onGuidanceVisibilitySuspended?(true)
        schedulePresentedTargetVisualProof(sessionID: id)
        return
      }
      if busy {
        // Keep exactly one inference alive; its target must cross a fresh
        // same-scope native proof before it can be painted.
        scheduleLiveGuidanceRefresh(sessionID: id)
        return
      }
    } else {
      liveVisualRechecks = 0
    }
    // A field focus often precedes typing. Keep the plan across the entire
    // edit burst. Its conditions are independently checked on the fresh frame.
    let pendingRoute = (nextHint ?? refreshHint)?.route != nil
      && (change == .layoutChanged || change == .focusChanged || change == .menuChanged)
    if pendingRoute || editSource != nil || isEdit || change == .visualChange
      || reason == "visualTargetChanged" {
      refreshHint = nextHint ?? refreshHint
    } else {
      refreshHint = nil
    }
    liveVisualProofTask?.cancel()
    liveVisualProofTask = nil
    displayedGuidanceMark = nil
    overlay.clear()
    guidanceSpeechTask?.cancel()
    guidanceSpeechTask = nil
    pendingGuidanceMark = nil
    if let currentGuidanceSpeech { guidanceSpeech.cancel(context: currentGuidanceSpeech) }
    currentGuidanceSpeech = nil
    record("guidance.live.changed.\(reason)")
    if listening { return }
    // A genuine mouse-down can open a same-app menu before mouse-up. Keep its
    // authenticated observation lease, while hiding obsolete visual geometry.
    if hasGuidanceInteractionHandoff?() == true {
      voice.stop()
      turn?.cancel()
      busy = false
      onGuidanceVisualsRevoked?(generation)
    } else {
      cancelActiveTurn(preservingLiveGuidance: true, preservingScrollPreview: keepScrollPreview)
    }
    scheduleLiveGuidanceRefresh(sessionID: id)
  }

  private func scheduleLiveGuidanceRefresh(sessionID: UUID) {
    guidanceRefreshTask?.cancel()
    guidanceRefreshTask = Task { @MainActor [weak self] in
      guard let self else { return }
      while self.guidanceRuntime.id == sessionID, !Task.isCancelled {
        if self.listening { return }
        let now = ProcessInfo.processInfo.systemUptime
        let quiet = self.delayedPageScope == nil ? 0.25 : 0.09
        guard let settle = self.guidanceRuntime.settleDelay(now: now, quiet: quiet) else { return }
        // Overlap fresh capture and exact text verification with the end of
        // the quiet interval. A mismatch still observes the full upload delay.
        let overlap = self.refreshHint?.route?.expectsExactEdit == true ? 0.25 : 0
        let delay = max(settle, self.editQuietUntil - now - overlap)
        if delay > 0 {
          do { try await Task.sleep(for: .seconds(delay)) } catch { return }
          continue
        }
        if self.hasGuidanceInteractionHandoff?() == true {
          do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
          continue
        }
        if self.busy {
          do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
          continue
        }
        let runtime = self.guidanceRuntime
        guard runtime.id == sessionID, self.guidanceModeArmed, self.screenGuidanceEnabled(),
          let workflow = self.guidanceSession.workflow
        else { return }
        if !runtime.hasHardChange {
          guard self.liveVisualRechecks == 0 else {
            self.endActiveGuidanceRuntime()
            self.guidanceSession.pause()
            self.notice =
              "The screen is still changing and the target could not be verified. Ask again when the control is visible."
            self.state = "Ready"
            return
          }
          self.liveVisualRechecks += 1
        }
        if self.guidanceForegroundPID() == ProcessInfo.processInfo.processIdentifier {
          self.stop()
          self.notice = "Return to the app you want help with, then resume guidance."
          return
        }
        self.guidanceSession.pause()
        guard self.guidanceSession.workflow?.canBeginCheck == true else {
          self.stop()
          self.notice = "This guide reached its bounded check limit. Start a new guide to continue."
          return
        }
        let edited = self.editSource
        let retained = edited ?? self.delayedPageScope
        self.delayedPageScope = nil
        if let retained, self.guidanceForegroundPID() != retained.foregroundPID {
          self.stop()
          return
        }
        let change = edited == nil
          ? "The active screen changed."
          : "The highlighted field may have changed. Inspect its current contents. If the requested value is present, mark the next unmet action. If incomplete, guide the remaining edit. Never ask for a separate Continue."
        self.record("guidance.live.freshCheck")
        self.guidanceRefreshTask = nil
        let request = ScreenGuidanceRequest(
          prompt: runtime.goal, step: workflow.checks.count, speakAloud: runtime.speakAloud,
          selectedScope: runtime.selectedScope)
        self.send(
          textOverride:
            change + " Verify the actual current state before offering the next step. Do not assume a click, typing, or previous instruction succeeded. Continue this original goal: "
            + runtime.goal,
          voiceOnly: true, speakAloud: runtime.speakAloud, guidanceRequest: request,
          transcriptText: "Check changed screen", continuingWorkflow: true,
          automaticSceneRecheck: true, retainedFrameScope: retained, preview: self.refreshHint)
        return
      }
    }
  }

  /// Visual-only activity does not spend a semantic model check while an
  /// already admitted control remains independently corroborated. This keeps
  /// the original click lease, frame identity and 45-second deadline intact.
  private func schedulePresentedTargetVisualProof(sessionID: UUID) {
    guard liveVisualProofTask == nil, let mark = displayedGuidanceMark else { return }
    liveVisualProofTask = Task { @MainActor [weak self] in
      guard let self else { return }
      let hard = self.guidanceRuntime.hardEpoch
      let stillOwned: @MainActor () -> Bool = {
        self.guidanceRuntime.id == sessionID && self.generation == mark.generation
          && self.guidanceRuntime.hardEpoch == hard && !self.guidanceRuntime.hasHardChange
          && ScreenEvidenceIdentity(mark.evidence).matches(self.evidence)
          && self.displayedGuidanceMark?.generation == mark.generation
          && self.activeGuidanceRequest == mark.request
          && (mark.request.map { ProcessInfo.processInfo.systemUptime < $0.expires } ?? true)
      }
      do {
        guard stillOwned() else { throw CancellationError() }
        let coveredEpoch = self.guidanceRuntime.sceneEpoch
        let fresh = try await self.refreshGuidanceEvidence(mark.evidence)
        // A drawer can leave the original control intact. Its unchanged
        // geometry says nothing about newly visible actions alongside it.
        guard !ScreenTargetFreshness.revealsControls(original: mark.evidence, refreshed: fresh)
        else { throw CancellationError() }
        do {
          _ = try await ScreenTargetFreshness.verified(
            target: mark.target, original: mark.evidence, refreshed: fresh)
        } catch {
          try Task.checkCancellation()
          _ = try await ScreenTargetFreshness.verifiedStableAccessibilityTarget(
            target: mark.target, original: mark.evidence, refreshed: fresh)
        }
        guard stillOwned(),
          self.guidanceRuntime.acknowledgeVisual(
            through: coveredEpoch, hardEpoch: hard)
        else { throw CancellationError() }
        self.liveVisualProofTask = nil
        guard !self.guidanceRuntime.isDirty else {
          self.schedulePresentedTargetVisualProof(sessionID: sessionID)
          return
        }
        self.motionSource = nil
        self.scrollPreview.stop()
        self.overlay.setGuidanceVisibilitySuspended(false)
        self.onGuidanceVisibilitySuspended?(false)
        self.guidanceRuntime.wait()
        self.record("guidance.live.visualTarget.corroborated")
      } catch {
        guard stillOwned(), !Task.isCancelled else { return }
        self.liveVisualProofTask = nil
        // The stream may be our only evidence of a missed click. Keep the
        // original display even if the pointer moved while the page opened.
        self.delayedPageScope = ScreenEvidenceIdentity(mark.evidence)
        self.receiveLiveGuidanceDirty(reason: "visualTargetChanged")
      }
    }
  }

  var guidanceProgressTitle: String? {
    guard let workflow = guidanceSession.workflow else { return nil }
    let step = workflow.actions.isEmpty ? "Guidance" : "Step \(workflow.actions.count)"
    let status: String
    switch workflow.phase {
    case .ready: status = "Ready to check"
    case .checking: status = "Checking the screen"
    case .awaitingUser: status = "Waiting for you"
    case .loading: status = "Waiting for the page"
    case .paused: status = "Paused"
    case .needsAttention: status = "Needs a fresh check"
    case .modelReportedComplete: status = "Model reports complete"
    case .independentlyVerified: status = "Result verified"
    case .abandoned: status = "Stopped"
    }
    return "\(step) · \(status)"
  }

  var guidanceProgressDetail: String {
    if let error { return String(error.prefix(480)) }
    if let issue = guidanceSession.persistenceIssue { return issue }
    if let notice { return String(notice.prefix(480)) }
    guard let workflow = guidanceSession.workflow else { return "" }
    if workflow.phase == .modelReportedComplete {
      return
        "The model assessed the latest screen. This result has not been independently verified."
    }
    if workflow.phase == .awaitingUser, let action = workflow.currentAction {
      return action.instruction
    }
    return workflow.checks.last?.summary ?? workflow.goal
  }

  var guidanceCanPause: Bool {
    guard let phase = guidanceSession.workflow?.phase else { return false }
    return [.ready, .checking, .awaitingUser, .loading, .needsAttention].contains(phase)
  }
  var guidanceCanResume: Bool {
    guard !busy, !listening, let workflow = guidanceSession.workflow else { return false }
    return workflow.phase == .paused && workflow.canBeginCheck
  }
  var guidanceCanRecheck: Bool {
    guard !busy, !listening, let workflow = guidanceSession.workflow else { return false }
    return [.awaitingUser, .needsAttention, .modelReportedComplete].contains(workflow.phase)
  }

  /// Current selection authority is independent from frame identity: internal
  /// refresh changes pixels, while an explicit replacement rotates this ID.
  func currentSelectedGuidanceScope() throws -> ScreenGuidanceCaptureScope {
    guard let frame = evidence, explicitManualEvidence?.matches(frame) == true,
      let selectionID = selectedCaptureSelectionID
    else {
      throw ProviderError.message("Choose screen context before continuing this guide.")
    }
    return try ScreenGuidanceCaptureScope(evidence: frame, selectionID: selectionID)
  }

  private func ownsSelectedGuidanceScope(_ scope: ScreenGuidanceCaptureScope) -> Bool {
    selectedCaptureSelectionID == scope.selectionID && scope.matches(evidence)
      && explicitManualEvidence?.matches(evidence) == true
  }

  var guidanceHasSelectedScope: Bool { (try? currentSelectedGuidanceScope()) != nil }

  var guidanceRequiresScopeChoice: Bool {
    guard let workflow = guidanceSession.workflow,
      let binding = guidanceWorkflowCapture, binding.workflowID == workflow.id
    else { return true }
    return binding.selectedScope.map { !ownsSelectedGuidanceScope($0) } ?? false
  }

  func pauseGuidance() { stop() }
  func abandonGuidance() {
    stop()
    guidanceSession.abandon()
    guidanceWorkflowCapture = nil
  }
  func resumeGuidance() { restartGuidance(scopeChoice: .retained) }
  func recheckGuidance() { restartGuidance(scopeChoice: .retained) }
  func resumeGuidanceWithSelectedContext() { restartGuidance(scopeChoice: .selected) }
  func resumeGuidanceOnCurrentScreen() { restartGuidance(scopeChoice: .currentScreen) }

  private enum GuidanceResumeScopeChoice { case retained, selected, currentScreen }

  private func restartGuidance(scopeChoice: GuidanceResumeScopeChoice) {
    guard screenGuidanceEnabled(), !busy, !listening,
      let workflow = guidanceSession.workflow,
      workflow.phase != .abandoned && workflow.phase != .independentlyVerified
    else { return }
    let selectedScope: ScreenGuidanceCaptureScope?
    do {
      switch scopeChoice {
      case .currentScreen:
        // This explicit UI action authorizes a new current-screen scope.
        selectedScope = nil
      case .selected:
        selectedScope = try currentSelectedGuidanceScope()
      case .retained:
        guard let binding = guidanceWorkflowCapture, binding.workflowID == workflow.id,
          binding.selectedScope.map(ownsSelectedGuidanceScope) ?? true
        else {
          notice = "Choose the selected area or current screen to resume this guide."
          return
        }
        selectedScope = binding.selectedScope
      }
    } catch {
      showError(error)
      return
    }
    stop()
    guard guidanceSession.workflow?.canBeginCheck == true else {
      notice = "This guide has reached its check limit. Start a new guide for further help."
      return
    }
    // A new request/check always captures fresh pixels. Saved progress carries
    // no scope; only a retained live binding or an explicit scope choice may resume.
    let request = ScreenGuidanceRequest(
      prompt: workflow.goal, step: workflow.checks.count, speakAloud: workflow.speakAloud,
      selectedScope: selectedScope)
    send(
      textOverride:
        "Recheck the current screen and continue this goal using the saved semantic progress. Do not assume any previous instruction succeeded. Original goal: "
        + workflow.goal,
      voiceOnly: true, speakAloud: workflow.speakAloud, guidanceRequest: request,
      transcriptText: "Resume guide", continuingWorkflow: true)
  }

  private func scheduleGuidanceLoadingCheck(token: GuidanceTurnToken, generation: UInt64) {
    guard guidanceSession.owns(token), guidanceSession.workflow?.phase == .loading,
      let request = activeGuidanceRequest, let frame = evidence,
      ScreenGuidancePolicy.permitsContinuation(step: request.step)
    else { return }
    let expectedEvidence = ScreenEvidenceIdentity(frame)
    guidanceLoadingTask?.cancel()
    guidanceLoadingTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
      guard let self, self.generation == generation, self.guidanceSession.owns(token),
        self.guidanceSession.workflow?.phase == .loading
      else { return }
      guard self.activeGuidanceRequest == request, expectedEvidence.matches(self.evidence),
        self.guidanceForegroundPID() == frame.foregroundPID,
        ProcessInfo.processInfo.systemUptime < request.expires, self.screenGuidanceEnabled()
      else {
        self.stop()
        self.notice = "The screen or guide changed while loading. Resume for a fresh check."
        return
      }
      self.guidanceLoadingTask = nil
      let next = ScreenGuidanceRequest(
        id: request.id, prompt: request.prompt, step: request.step + 1,
        expires: request.expires, speakAloud: request.speakAloud,
        selectedScope: request.selectedScope)
      self.record("guidance.loading.freshCheck")
      self.send(
        textOverride:
          "The previous fresh screen showed loading. Check this new capture for settlement; do not repeat the user action or assume success. If it is still loading, say so. Original goal: "
          + request.prompt,
        voiceOnly: true, speakAloud: request.speakAloud, guidanceRequest: next,
        expectedGuidanceForegroundPID: frame.foregroundPID,
        transcriptText: "Check loading page", continuingWorkflow: true)
    }
  }

  /// A task can stall when a provider describes the next click in prose or
  /// reports intermediate progress without a mark. Replan once from new pixels.
  /// Keep the original request, foreground, selection, expiry and check budget.
  /// A clarification, loading page or completed task follows its usual path.
  private func resolveLiveGuidanceReply(
    token: GuidanceTurnToken, previousPrompt: String, alreadyRetried: Bool,
    expectedEvidence: ScreenEvidenceIdentity?
  ) throws -> Bool {
    guard guidanceSession.owns(token), let workflow = guidanceSession.workflow,
      let request = activeGuidanceRequest, guidanceRuntime.isActive,
      !guidanceRuntime.isDirty, !Task.isCancelled
    else { throw CancellationError() }
    let assessment = workflow.checks.last
    let goalNeedsMark = !workflow.actions.isEmpty
      || GuidanceIntent.expectsMark(text: request.prompt)
    let missing = assessment?.outcome == .progress || assessment?.outcome == .unchanged
      || (assessment?.outcome == nil && goalNeedsMark)
    if missing {
      let unresolved = "I can’t verify the next step yet. Show the relevant control or result, then recheck the guide."
      try guidanceSession.finishTurn(token: token, fallbackSummary: unresolved)
      if !alreadyRetried, guidanceSession.workflow?.canBeginCheck == true,
        guidanceModeArmed, screenGuidanceEnabled(), let frame = evidence,
        expectedEvidence?.matches(frame) == true, guidanceForegroundPID() == frame.foregroundPID,
        request.selectedScope.map(ownsSelectedGuidanceScope) ?? true,
        ProcessInfo.processInfo.systemUptime < request.expires,
        ScreenGuidancePolicy.permitsContinuation(step: request.step)
      {
        let next = ScreenGuidanceRequest(
          id: request.id, prompt: request.prompt, step: request.step + 1,
          expires: request.expires, speakAloud: request.speakAloud,
          selectedScope: request.selectedScope)
        record("guidance.missingTarget.freshCheck")
        send(
          textOverride: """
            The last check supplied no usable mark. Inspect this fresh capture. Mark the next
            visible action or the control that reveals it. For a screen explanation mark the
            relevant content. Only report complete with visible evidence of the entire result.
            If blocked, emit uncertain and ask one specific question.
            Request to continue: \(previousPrompt)
            """,
          voiceOnly: true, speakAloud: request.speakAloud, guidanceRequest: next,
          expectedGuidanceForegroundPID: frame.foregroundPID, continuingWorkflow: true,
          recoveringMissingTarget: true, retainedFrameScope: expectedEvidence)
        return true
      }
      guidanceNarration = unresolved
    } else if assessment?.outcome == .goalComplete,
      guidanceNarration?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
    {
      guidanceNarration = assessment?.summary
    }
    if let guidanceNarration, !guidanceNarration.isEmpty {
      messages.append(ChatLine(role: "assistant", text: guidanceNarration))
    }
    return false
  }

  private func previewStreamedGeometry(
    _ geometry: ProviderTarget, generation: UInt64, expected: ScreenEvidenceIdentity?
  ) {
    // Validate candidate eligibility for a planned click. Only the rectangle
    // leaves this function, so this cannot arm the click observer.
    var lookup = geometry
    if lookup.shape == "ellipse" { lookup.advanceOn = "click" }
    guard generation == self.generation, responsePolicy.route == .screenGuidance,
      guidanceRuntime.isActive, !guidanceRuntime.isDirty, !acceptedGuidanceTarget,
      let frame = evidence, expected?.matches(frame) == true,
      let resolved = try? frame.resolvingTarget(lookup),
      let rect = ScreenGuidancePolicy.targetRect(resolved, in: frame.screenRect)
    else { return }
    // Tiny differences between predictions and the new model box should
    // not restart the flight. The final mark always uses the exact new box.
    if let shown = previewRect, shown.insetBy(dx: -4, dy: -4).contains(CGPoint(x: rect.midX, y: rect.midY)),
      rect.insetBy(dx: -4, dy: -4).contains(CGPoint(x: shown.midX, y: shown.midY)) { return }
    record("guidance.preview.streamedGeometry")
    // A streamed box can precede the full instruction by only one frame.
    // Glide immediately without flashing a second label for that short gap.
    checkPossibleDestination(frame: frame, generation: generation, showPanel: false) { rect }
  }

  private func clearCheckingPreview() {
    guard previewOwner != nil else { return }
    previewOwner = nil
    previewRect = nil
    checkingTask?.cancel()
    checkingTask = nil
    checkingPanel.hide()
    onGuidancePreview?(generation, nil)
  }

  /// Run local verification alongside inference. No extra screenshot or model
  /// request. A late match must never draw over a confirmed mark or a new turn.
  private func checkPossibleDestination(
    frame: ScreenEvidence, generation: UInt64, showPanel: Bool = true,
    destination: @escaping @Sendable () async -> CGRect?
  ) {
    clearCheckingPreview()
    let owner = UUID()
    previewOwner = owner
    checkingTask = Task { @MainActor [weak self] in
      defer { if self?.previewOwner == owner { self?.clearCheckingPreview() } }
      guard let rect = await destination() else { return }
      let identity = ScreenEvidenceIdentity(frame)
      let deadline = min(frame.capturedAt + ScreenGuidancePolicy.admissionEvidenceAge,
        ProcessInfo.processInfo.systemUptime + 5)
      var showing = false
      while !Task.isCancelled, let self, self.previewOwner == owner,
        self.generation == generation, self.busy, !self.acceptedGuidanceTarget,
        self.guidanceRuntime.isActive, !self.guidanceRuntime.isDirty,
        self.screenGuidanceEnabled(), identity.matches(self.evidence),
        self.guidanceForegroundPID() == frame.foregroundPID,
        ProcessInfo.processInfo.systemUptime < deadline,
        let request = self.activeGuidanceRequest,
        ProcessInfo.processInfo.systemUptime < request.expires,
        request.selectedScope.map(self.ownsSelectedGuidanceScope) ?? true,
        frame.windowID == nil || self.selectedWindowVisibility(frame, rect)
      {
        if !showing {
          self.previewRect = rect
          if showPanel {
            self.checkingPanel.show(rect, within: frame.screenRect)
            self.record("guidance.preview.visible")
          }
          self.onGuidancePreview?(generation, rect)
          showing = true
        }
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      }
    }
  }

  /// An observed user click requests fresh perception, never an automatic click
  /// or an assumption that the previous instruction succeeded.
  func beginScreenGuidance(_ prompt: String, speakAloud: Bool = true) {
    guard screenGuidanceEnabled() else { return }
    send(
      textOverride: prompt, voiceOnly: true, speakAloud: speakAloud,
      guidanceRequest: ScreenGuidanceRequest(prompt: prompt, speakAloud: speakAloud))
  }

  func continueScreenGuidance(
    request: ScreenGuidanceRequest, expectedEvidence: ScreenEvidenceIdentity, generation: UInt64,
    observation: ScreenGuidanceContinuationObservation = .click
  ) {
    guard generation == self.generation, activeGuidanceRequest == request,
      ScreenGuidancePolicy.permitsContinuation(step: request.step), request.expires.isFinite,
      ProcessInfo.processInfo.systemUptime < request.expires,
      screenGuidanceEnabled(),
      expectedEvidence.matches(evidence),
      request.selectedScope.map(ownsSelectedGuidanceScope) ?? true
    else { return }
    if observation != .releaseUnobserved, let token = guidanceTurnToken, guidanceSession.owns(token) {
      do {
        try guidanceSession.observeAction(
          token: token, kind: observation == .click ? .click : .manualContinue)
      } catch {
        showError(error)
        return
      }
    }
    let next = ScreenGuidanceRequest(
      id: request.id, prompt: request.prompt, step: request.step + 1, expires: request.expires,
      speakAloud: request.speakAloud, selectedScope: request.selectedScope)
    let instruction = guidanceContinuationText(
      request: request, next: next, observation: observation)
    send(
      textOverride: instruction, voiceOnly: true, speakAloud: request.speakAloud,
      guidanceRequest: next,
      expectedGuidanceForegroundPID: expectedEvidence.foregroundPID,
      transcriptText: observation == .releaseUnobserved ? "Check changed screen" : "Continue",
      continuingWorkflow: true, automaticSceneRecheck: observation == .releaseUnobserved,
      retainedFrameScope: observation == .releaseUnobserved ? expectedEvidence : nil,
      // A missing release is never click evidence. A route can independently
      // prove a new page and control from the fresh image, without a click.
      preview: observation == .releaseUnobserved && nextHint?.route == nil ? nil : nextHint)
    if observation != .explicitContinue, guidanceRuntime.isActive, activeGuidanceRequest == next {
      postClickGeneration = self.generation
    }
  }

  private func guidanceContinuationText(
    request: ScreenGuidanceRequest, next: ScreenGuidanceRequest,
    observation: ScreenGuidanceContinuationObservation
  ) -> String {
    let observedAction: String
    switch observation {
    case .click:
      observedAction = "The user clicked the highlighted control. This is not proof that the click succeeded."
    case .explicitContinue:
      observedAction = "The user requested Continue after a manual step. This requests a fresh check; it is not proof that any typing, dragging or other action happened or succeeded."
    case .releaseUnobserved:
      observedAction = "The pointer went down on the highlighted control, but activation is unknown. Check the new page before deciding what remains."
    }
    return """
      \(observedAction) Inspect the new screen capture to verify what changed. If that revealed a menu or sidebar, guide its next distinct nested control rather than repeating the opener. Continue the original functional goal using actual current app labels, even if the user named the app colloquially. Copy candidate IDs only from this fresh frame. If the task is complete, say so without another target. If progress is unclear, explain the ambiguity rather than invent a control.
      Original task: \(request.prompt)
      Guidance step: \(next.step)
      """
  }
  private func prepareRoute(
    _ steps: [GuidanceRouteStep], previous: ProviderTarget, source: ScreenEvidence
  ) {
    guard responsePolicy.route == .screenGuidance, guidanceRuntime.isActive, nextHint == nil,
      let route = PendingGuidanceRoute(steps: steps, source: source)
    else { return }
    nextHint = GuidanceLookahead(source: source, previous: previous, route: route)
    record("guidance.route.prepared")
  }

  private func acceptTextPreview(_ preview: ProviderTextPreview, generation: UInt64) async throws {
    guard generation == self.generation else { throw CancellationError() }
    if let scope = activeGuidanceRequest?.selectedScope, !ownsSelectedGuidanceScope(scope) {
      throw CancellationError()
    }
    // A standalone explanation owns its complete semantic captions. Previewing
    // future narration here would reveal it before its visual/speech beat.
    guard !explanationPlaybackEnabled, responsePolicy.route != .screenGuidance else { return }
    // Inert presentation only. Chat, speech, scenes and actions still wait for
    // a complete validated ProviderUnit through accept(_:generation:...).
    if !receivedTextPreview && !preview.text.isEmpty {
      receivedTextPreview = true
      record("cursor.firstTextPreview.received")
    }
    while onCursorTextPreview?(generation, preview) == false {
      // Bound presentation without accelerating words or dropping a paragraph.
      // This suspends one provider task; it never blocks the render/audio thread.
      try await Task.sleep(for: .milliseconds(50))
      guard generation == self.generation else { throw CancellationError() }
      try Task.checkCancellation()
    }
  }
  func accept(_ unit: ProviderUnit, generation: UInt64, expectedEvidence: ScreenEvidenceIdentity?)
    throws
  {
    guard generation == self.generation else { throw CancellationError() }
    if responsePolicy.route == .screenGuidance, guidanceRuntime.isDirty {
      throw CancellationError()
    }
    if let scope = activeGuidanceRequest?.selectedScope, !ownsSelectedGuidanceScope(scope) {
      throw CancellationError()
    }
    if unit.type == "text" || unit.type == "guidanceStatus" { clearCheckingPreview() }
    switch unit.type {
    case "lookahead":
      if let steps = unit.route, let previous = hintSource, let evidence,
        expectedEvidence?.matches(evidence) == true
      {
        prepareRoute(steps, previous: previous, source: evidence)
        return
      }
      // Never route speculative output through the normal target/action path.
      guard responsePolicy.route == .screenGuidance, guidanceRuntime.isActive,
        nextHint == nil, let previous = hintSource,
        let payload = unit.plan?.first?.target ?? unit.target,
        let evidence, expectedEvidence?.matches(evidence) == true,
        let proposed = try? evidence.resolvingTarget(payload),
        ScreenGuidancePolicy.targetRect(proposed, in: evidence.screenRect) != nil
      else { return }
      let plan = unit.plan.flatMap {
        GuidanceLocalPlan(source: evidence, first: previous, plan: $0, goal: guidanceRuntime.goal)
      }
      guard unit.plan == nil || plan != nil else { return }
      nextHint = GuidanceLookahead(source: evidence, previous: previous, proposed: proposed, plan: plan)
      if plan != nil { record("guidance.local.prepared") }
      record("guidance.preview.prepared")
    case "nextSteps":
      guard responsePolicy.route == .conversation, responsePolicy.requestsNextSteps, busy,
        nextStepPreferences.allows(at: Date()), followUpRow == nil,
        let last = messages.last, last.role == "assistant", !last.text.isEmpty,
        let questions = unit.nextSteps?.values, !questions.isEmpty
      else { return }
      followUpRow = FollowUpRow(id: last.id, generation: generation, questions: questions)
    case "guidanceStatus":
      guard responsePolicy.route == .screenGuidance, !guidanceStatusReceived,
        let assessment = unit.guidance,
        !assessment.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        assessment.summary.utf8.count <= 2_048
      else {
        throw ProviderError.message("Invalid or duplicate screen-guidance assessment.")
      }
      guard let evidence, let expectedEvidence, expectedEvidence.matches(evidence),
        ProcessInfo.processInfo.systemUptime >= evidence.capturedAt,
        ProcessInfo.processInfo.systemUptime - evidence.capturedAt
          < ScreenGuidancePolicy.admissionEvidenceAge
      else {
        throw ProviderError.message(
          "The guidance assessment used a changed screen. Recheck the current screen.")
      }
      try requireGuidanceForeground(evidence.foregroundPID)
      guidanceStatusReceived = true
      if let token = guidanceTurnToken, guidanceSession.owns(token) {
        let outcome: GuidanceWorkflow.AssessmentOutcome
        switch assessment.status {
        case .progress: outcome = .progress
        case .unchanged: outcome = .unchanged
        case .loading: outcome = .loading
        case .uncertain: outcome = .uncertain
        case .complete: outcome = .goalComplete
        }
        try guidanceSession.assess(token: token, outcome: outcome, summary: assessment.summary)
        record("guidance.assessment.\(assessment.status.rawValue)")
      }
    case "text":
      guard let text = unit.text, text.utf8.count <= 32000 else {
        throw ProviderError.message("Invalid text unit.")
      }
      if explanationPlaybackEnabled {
        try explanationPlayback.checkCapacity(document: nil, narration: text)
      }
      if followUpRow != nil { clearFollowUps() }
      if responsePolicy.route == .screenGuidance, guidanceRuntime.isActive {
        // Wait for the structured status or target before showing or speaking a
        // live draft. Otherwise a failed attempt can announce success too early.
        let draft = guidanceNarration.map { $0 + "\n" + text } ?? text
        guard draft.utf8.count <= 32_000 else {
          throw ProviderError.message("The guidance explanation is too long.")
        }
        guidanceNarration = draft
        record("semantic.text.accepted")
        return
      }
      let line = ChatLine(role: "assistant", text: text)
      messages.append(line)
      drawingRecording?.appendText(line)
      if responsePolicy.route == .screenGuidance { guidanceNarration = text }
      record("semantic.text.accepted")
      if explanationPlaybackEnabled {
        try explanationPlayback.enqueue(document: nil, narration: text)
      } else if responsePolicy.route != .screenGuidance {
        speakNarration(text)
      }
    case "scene":
      guard responsePolicy.allowsNotebook else {
        record("visual.suppressed.responsePolicy")
        return
      }
      guard let outputSceneBinding else { throw CancellationError() }
      let expectedBase = try outputSceneBinding.checkedBase(
        currentID: scene?.id, currentRevision: scene?.revision,
        proposedBase: outputSceneIncludesExistingNotebook ? unit.baseDocumentRevision : nil)
      if !outputSceneIncludesExistingNotebook, let base = unit.baseDocumentRevision, base != 0 {
        throw ProviderError.message("A new notebook must start at document revision zero.")
      }
      let note = explanationPlaybackEnabled ? explanationPlayback.nextNote(unit.note) : nil
      let spoken = unit.narration?.trimmingCharacters(in: .whitespacesAndNewlines)
      let lessonNarration = spoken?.isEmpty == false ? unit.narration : note?.text
      if unit.isNoteOnly {
        // A writing beat shares the current revision and gets a distinct render
        // acknowledgement. Never attach notes to a stale or invisible notebook.
        guard explanationPlaybackEnabled, committedSceneForTurn, let document = scene,
          ExplanationPlayback.hasRenderableContent(document), let note
        else { return }
        let line = ChatLine(role: "assistant", text: lessonNarration ?? note.text)
        try explanationPlayback.enqueue(
          document: document, narration: line.text, focusID: unit.focusID, note: note)
        guard self.generation == generation else { throw CancellationError() }
        drawingRecording?.appendNote(note, narration: line, focusID: unit.focusID)
        messages.append(line)
        record("visual.note.accepted")
        return
      }
      let accepted = try ProviderSceneBoundary.admit(
        responsePolicy.includesExistingNotebook ? unit : ProviderSceneBoundary.newIllustration(unit),
        to: outputSceneIncludesExistingNotebook
          ? scene ?? SceneDocument(title: unit.title ?? "Explanation", width: 900, height: 560)
          : SceneDocument(title: unit.title ?? "Explanation", width: 900, height: 560),
        baseRevision: outputSceneIncludesExistingNotebook ? expectedBase : 0)
      let document = accepted.document
      if let narration = unit.narration, narration.utf8.count > 32_000 {
        throw ProviderError.message("Oversized scene narration.")
      }
      if explanationPlaybackEnabled {
        try explanationPlayback.checkCapacity(
          document: document, narration: lessonNarration, focusID: unit.focusID)
      }
      if responsePolicy.requiredVisual == .diagram2D,
        document.nodes.contains(where: { $0.spatial3D != nil || $0.kind == .mesh })
      {
        throw ProviderError.message("The model supplied a 3D part for the requested 2D drawing.")
      }
      snapshotUndo()
      committingExplanationScene = true
      scene = document
      committingExplanationScene = false
      committedSceneForTurn = true
      explanationCanonicalTip = document
      self.outputSceneBinding = NotebookTurnBinding(
        documentID: document.id, revision: document.revision)
      outputSceneIncludesExistingNotebook = true
      section = "Notebook"
      if explanationPlaybackEnabled {
        // Saving and revision checks always use the canonical document. Only
        // the native floating surface consumes these ordered snapshots.
        try explanationPlayback.enqueue(
          document: document, narration: lessonNarration, focusID: unit.focusID, note: note)
      } else {
        explanationPresentation = nil
        if !scenePresentedForTurn {
          scenePresentedForTurn = true
          onSceneReady?()
        }
      }
      guard self.generation == generation else { throw CancellationError() }
      let narration = lessonNarration.flatMap {
        $0.isEmpty ? nil : ChatLine(role: "assistant", text: $0)
      }
      drawingRecording?.appendScene(
        document, transaction: accepted.transaction, narration: narration, focusID: unit.focusID,
        note: note)
      if let narration {
        messages.append(narration)
        if !explanationPlaybackEnabled { speakNarration(narration.text) }
      }
      record("visual.accepted")
    case "target":
      guard responsePolicy.route == .screenGuidance else {
        record("guidance.suppressed.responsePolicy")
        return
      }
      setGuidanceStage(.target, generation: generation)
      guard let payload = unit.target, payload.instruction.utf8.count <= 32_000,
        payload.awaitUser != true || payload.advanceOn == "manual",
        (payload.label?.prefix(81).count ?? 0) <= 80
      else { throw ProviderError.message("Invalid or oversized screen guidance target.") }
      guard let evidence, let expectedEvidence, expectedEvidence.matches(evidence)
      else {
        throw ProviderError.message(
          "The selected screen evidence changed. Capture again before requesting guidance.")
      }
      let resolved = try evidence.resolvingTarget(payload)
      let target = GuidanceTargetPresentation.styled(resolved)
      if let request = activeGuidanceRequest {
        guard screenGuidanceEnabled(),
          ProcessInfo.processInfo.systemUptime < request.expires
        else { throw CancellationError() }
      }
      let primaryAction =
        target.advanceOn == "click"
        || (target.advanceOn == "manual" && target.awaitUser == true)
      if primaryAction, let token = guidanceTurnToken, guidanceSession.owns(token),
        let workflow = guidanceSession.workflow
      {
        guard workflow.actions.count < GuidanceWorkflow.maximumActions,
          workflow.checks.count < GuidanceWorkflow.maximumChecks,
          workflow.currentAction?.checkID != token.checkID
        else {
          throw ProviderError.message(
            "This guide reached its action/check limit or emitted a second action. Start a new guide to continue."
          )
        }
      }
      if primaryAction, let token = guidanceTurnToken, guidanceSession.owns(token) {
        try guidanceSession.validateAction(
          token: token, instruction: String(target.instruction.prefix(480)),
          label: target.label, kind: target.advanceOn == "click" ? .click : .manual)
      }
      if evidence.windowID != nil {
        guard let rect = ScreenGuidancePolicy.targetRect(target, in: evidence.screenRect),
          selectedWindowVisibility(evidence, rect)
        else {
          throw ProviderError.message(
            "The target could not be verified in the selected window. Bring that window forward and recheck this guide."
          )
        }
        record("guidance.window.admission.accepted")
      }
      try overlay.validate(target: target, evidence: evidence)
      clearCheckingPreview()
      refreshHint = nil
      hintSource = primaryAction ? target : nil
      if primaryAction, let steps = unit.route {
        prepareRoute(steps, previous: target, source: evidence)
      }
      motionSource = nil
      scrollPreview.stop()
      let layout = overlay.makeLayout(target: target, evidence: evidence, showInstruction: true)
      let introDelay =
        onCursorTargetPlanned?(generation, target, evidence, layout)
        ?? onCursorTargetAccepted?(generation, target, evidence) ?? 0
      let useSpeech =
        (configuration.speechEnabled || turnSpeaksAloud)
        && narrationGate.allows(target.instruction)
      if primaryAction, let token = guidanceTurnToken, guidanceSession.owns(token) {
        try guidanceSession.presentAction(
          token: token, instruction: String(target.instruction.prefix(480)),
          label: target.label, kind: target.advanceOn == "click" ? .click : .manual)
      }
      let context = GuidanceSpeechBeatContext(
        generation: generation, leaseID: UUID(), evidence: ScreenEvidenceIdentity(evidence))
      if currentGuidanceSpeech != nil { voice.stop() }
      guidanceSpeechTask?.cancel()
      currentGuidanceSpeech = context
      pendingGuidanceMark = (context, target, evidence, activeGuidanceRequest)
      pendingGuidanceLayout = layout
      markArrival = ProcessInfo.processInfo.systemUptime + min(2, max(0, introDelay))
      explanationStop = nil
      if !primaryAction {
        let trace = GuidanceMarkTrace(target: layout.target, shape: target.shape)
        let count = GuidanceAnnotationLayout.labelText(target: target).count
        let writing = GuidanceAnnotationLayout.revealDuration(count: count)
        let dwell = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
          ? 0.75 : trace.duration + max(0.85, writing + GuidanceMarkTrace.labelDelay + GuidanceAnnotationLayout.labelFadeDuration)
        explanationStop = (context, markArrival + dwell)
      }
      presentingGuidance = useSpeech
      acceptedGuidanceTarget = true
      messages.append(ChatLine(role: "assistant", text: target.instruction))
      if useSpeech {
        // Arm confirmed controls before speech startup. The bright trace and
        // narration still follow the cursor. A fast click cancels this beat.
        if primaryAction {
          showGuidanceMark(context: context)
          guard currentGuidanceSpeech == context else { throw CancellationError() }
        }
        guidanceSpeechTask = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: .seconds(min(2, max(0, introDelay)))) } catch { return }
          guard let self, self.currentGuidanceSpeech == context,
            self.generation == context.generation, !self.guidanceRuntime.isDirty,
            context.evidence.matches(self.evidence)
          else { return }
          guard
            self.guidanceSpeech.begin(
              context: context, text: target.instruction, nativeSpeech: true)
          else { return }
          self.showGuidanceMark(context: context)
          guard self.currentGuidanceSpeech == context else { return }
          if self.voice.speak(target.instruction, context: context.voiceContext) {
            _ = self.narrationGate.admit(target.instruction)
            self.record("guidance.narration.enqueued")
          } else {
            _ = self.guidanceSpeech.fallBackToText(context: context)
            if !self.guidanceCaptionAvailable {
              self.guidanceSpeech.finishTextFallback(context: context)
            }
          }
        }
      } else {
        guard guidanceSpeech.begin(context: context, text: target.instruction, nativeSpeech: false)
        else { throw CancellationError() }
        if !guidanceCaptionAvailable { guidanceSpeech.finishTextFallback(context: context) }
      }
      record("guidance.presented.awaitingUser")
      setGuidanceStage(.provider, generation: generation)
    default: throw ProviderError.message("Unsupported model output kind: \(unit.type)")
    }
  }
  private func configureGuidanceSpeech() {
    guidanceSpeech.onCaptionStarted = { [weak self] context, text, nativeSpeech in
      guard let self else { return }
      self.guidanceCaptionAvailable =
        self.onGuidanceCaptionStarted?(
          text, context.voiceContext, nativeSpeech) == true
    }
    guidanceSpeech.onMarkStart = { [weak self] context in
      self?.showGuidanceMark(context: context)
    }
    guidanceSpeech.onCaptionUpdate = { [weak self] update in
      self?.onNarrationCaptionUpdate?(update)
    }
    guidanceSpeech.onCaptionFinished = { [weak self] context in
      self?.onNarrationCaptionFinished?(context.voiceContext)
    }
    guidanceSpeech.onFinished = { [weak self] context, reason in
      guard let self, self.currentGuidanceSpeech == context else { return }
      self.currentGuidanceSpeech = nil
      self.pendingGuidanceMark = nil
      self.pendingGuidanceLayout = nil
      self.guidanceSpeechTask = nil
      self.presentingGuidance = false
      self.record("guidance.narration.\(reason.rawValue)")
      if !self.busy && !self.voice.hasPendingSpeech { self.state = "Ready" }
      self.updateBadge()
    }
  }

  private func showGuidanceMark(context: GuidanceSpeechBeatContext) {
    guard let pending = pendingGuidanceMark, pending.context == context,
      currentGuidanceSpeech == context, generation == context.generation,
      !guidanceRuntime.isDirty, context.evidence.matches(evidence)
    else { return }
    do {
      if guidanceRuntime.isActive {
        guard guidanceForegroundPID() == pending.evidence.foregroundPID else {
          throw ProviderError.message(
            "The foreground changed before this instruction. Recheck the screen.")
        }
      }
      if pending.evidence.windowID != nil {
        guard
          let rect = ScreenGuidancePolicy.targetRect(
            pending.target, in: pending.evidence.screenRect),
          selectedWindowVisibility(pending.evidence, rect)
        else { throw CancellationError() }
      }
      try overlay.show(
        target: pending.target, evidence: pending.evidence, showInstruction: true,
        append: !guidanceRuntime.isActive,
        introDelay: min(2, max(0, markArrival - ProcessInfo.processInfo.systemUptime)),
        ownerGeneration: generation,
        layout: pendingGuidanceLayout)
      displayedGuidanceMark = (pending.target, pending.evidence, generation, pending.request)
      // A newly admitted mark is progress for visual recovery. A later page
      // transition gets its own bounded recheck instead of ending the guide.
      liveVisualRechecks = 0
      editSource = nil
      editQuietUntil = 0
      liveObserver.watchEntry(pending.target.awaitUser == true ? pending.target : nil)
      pendingGuidanceMark = nil
      if let request = pending.request {
        onScreenGuidanceTargetAccepted?(pending.target, pending.evidence, generation, request)
      }
      guidanceRuntime.wait()
      record("guidance.target.nativeSubmitted")
      measureFirstVoiceMark(frameID: pending.evidence.frameID)
    } catch {
      finishTurnFailure(error: error, generation: context.generation, policy: responsePolicy)
    }
  }

  /// Sample native presentation after submission. No screenshot, transcript
  /// or app identity is retained in this session-only latency readout.
  private func measureFirstVoiceMark(frameID: UUID) {
    guard let clock = firstMarkClock, clock.generation == generation else { return }
    firstMarkClock = nil
    Task { @MainActor [weak self] in
      for _ in 0..<60 {
        do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        guard let self, self.generation == clock.generation else { return }
        guard self.overlay.hasPresentedContour(frameID: frameID, owner: clock.generation)
        else { continue }
        let ms = Int(((ProcessInfo.processInfo.systemUptime - clock.release) * 1_000).rounded())
        let events = Set(self.trace.reversed().prefix(128).filter {
          $0["generation"] == String(clock.generation)
        }.compactMap { $0["event"] })
        let path: String
        if events.contains("guidance.first.confirmed") || events.contains("guidance.index.confirmed") {
          path = "verified on this Mac"
        } else if events.contains("guidance.early.confirmed") {
          path = "model analysis started during speech"
        } else {
          path = "model checked after release"
        }
        self.lastVoiceMarkTiming = "Last visible voice mark took \(ms) ms from release (\(path))."
        return
      }
    }
  }

  private func speakNarration(_ text: String) {
    guard configuration.speechEnabled || turnSpeaksAloud, narrationGate.allows(text) else { return }
    if voice.speak(text) { _ = narrationGate.admit(text) }
  }

  private func attachDrawingReplay(generation: UInt64) async {
    guard let recording = drawingRecording, let document = scene,
      messages.last(where: { $0.role == "user" })?.id == recording.questionID
    else { return }
    drawingRecording = nil
    let answerID = recording.answerID ?? UUID()
    let remaining = messages.reduce(DrawingReplay.conversationBudget) {
      $0 - ($1.drawing?.count ?? 0)
    }
    do {
      let data = try await recording.encode(
        answerID: answerID, final: document, remaining: remaining)
      guard self.generation == generation, !Task.isCancelled, scene == document,
        messages.last(where: { $0.role == "user" })?.id == recording.questionID
      else { return }
      if recording.answerID == nil {
        messages.append(
          ChatLine(id: answerID, role: "assistant", text: document.title, drawing: data))
      } else if let index = messages.lastIndex(where: {
        $0.id == answerID && $0.role == "assistant"
      }) {
        messages[index].drawing = data
      }
    } catch {
      guard self.generation == generation, !Task.isCancelled else { return }
      notice =
        "The drawing is available now, but replay could not be saved. " + error.localizedDescription
    }
  }

  /// A replay owns only a presentation generation. No notebook edit, transcript
  /// message, screen request or provider call is issued by this path.
  @discardableResult func replayDrawing(messageID: UUID) -> Task<Void, Never>? {
    guard !busy, !listening, !pushToTalkActive,
      let index = messages.firstIndex(where: { $0.id == messageID }),
      messages[index].role == "assistant", let data = messages[index].drawing,
      let questionID = messages[..<index].last(where: { $0.role == "user" })?.id
    else { return nil }
    stop()
    error = nil
    let policy = ResponsePolicy(
      route: .notebook, includesExistingNotebook: false, permitsScreenEvidence: false)
    let current = beginResponseGeneration(policy)
    outputSceneBinding = nil
    explanationPresentation = nil
    replayedDrawingID = messageID
    turn = Task { @MainActor [weak self] in
      do {
        let beats = try await DrawingReplay.playback(
          data, questionID: questionID, answerID: messageID)
        guard let self, self.generation == current, self.replayedDrawingID == messageID,
          !Task.isCancelled
        else { return }
        self.onCursorResponseStarted?(current, false)
        for beat in beats {
          guard self.generation == current, self.replayedDrawingID == messageID else { return }
          try self.explanationPlayback.enqueue(
            document: beat.document, narration: beat.narration, focusID: beat.focusID, note: beat.note)
        }
      } catch {
        guard let self, self.generation == current else { return }
        self.finishTurnFailure(error: error, generation: current, policy: policy)
      }
    }
    return turn
  }

  func acknowledgeExplanationRenderSubmitted(_ presentation: ExplanationPresentation) {
    guard explanationPlaybackEnabled, presentation == explanationPresentation,
      presentation.generation == generation, scene == explanationCanonicalTip
    else { return }
    guard explanationRenderWaitID == presentation.beatID else { return }
    explanationRenderWait?.cancel()
    explanationRenderWaitID = nil
    if replayedDrawingID != nil {
      // Cached steps can otherwise replace each other within a single display frame.
      explanationRenderWait = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        self?.advanceRenderedExplanation(presentation)
      }
    } else {
      advanceRenderedExplanation(presentation)
    }
  }

  private func advanceRenderedExplanation(_ presentation: ExplanationPresentation) {
    guard presentation == explanationPresentation, presentation.generation == generation,
      explanationPlaybackEnabled, scene == explanationCanonicalTip
    else { return }
    explanationRenderWait = nil
    if explanationPlayback.acknowledgeRenderSubmitted(
      beatID: presentation.beatID, generation: presentation.generation,
      documentID: presentation.document.id, revision: presentation.document.revision)
    {
      record("explanation.visual.renderSubmitted")
    }
  }

  private func startExplanationNarration(context: VoiceNarrationContext, text: String) {
    guard explanationPlaybackEnabled, context.generation == generation,
      scene == explanationCanonicalTip
    else { return }
    currentExplanationNarration = (context, text)
    narratedPointing = nil
    if let visible = explanationPresentation, visible.generation == context.generation {
      // Structured providers can publish geometry and its spoken line separately.
      // Only the first line inherits the preceding visual's initial focus.
      narratedPointing = NarratedPointing(
        document: visible.document, text: text,
        initial: unspokenPresentationID == visible.beatID ? visible.focusID : nil)
    }
    unspokenPresentationID = nil
    let useSpeech = (configuration.speechEnabled || turnSpeaksAloud) && narrationGate.allows(text)
    if useSpeech { _ = onNarrationCaptionStarted?(text, context, true) }
    guard explanationPlaybackEnabled, context.generation == generation,
      currentExplanationNarration?.context == context
    else { return }
    if useSpeech { beginExplanationFocus(context: context) }
    guard explanationPlaybackEnabled, context.generation == generation,
      currentExplanationNarration?.context == context
    else { return }
    if useSpeech, voice.speak(text, context: context) {
      guard explanationPlaybackEnabled, context.generation == generation,
        currentExplanationNarration?.context == context
      else { return }
      _ = narrationGate.admit(text)
      record("explanation.narration.enqueued")
      return
    }
    // Voice off, deduplicated or declined: the local word reveal is an explicit
    // completion clock. It never impersonates AVSpeech playback progress.
    startExplanationTextFallback(context: context, text: text)
  }

  private func startExplanationTextFallback(context: VoiceNarrationContext, text: String) {
    guard currentExplanationNarration?.context == context, context.generation == generation,
      explanationPlaybackEnabled
    else { return }
    record("explanation.narration.textFallback")
    let captionAvailable = onNarrationCaptionStarted?(text, context, false) == true
    beginExplanationFocus(context: context)
    if !captionAvailable {
      // Even with both speech and captions disabled the pen may still be
      // constructing this step. Use the same bounded visual completion gate.
      finishSpokenLesson(context)
    }
  }

  private func beginExplanationFocus(context: VoiceNarrationContext) {
    guard explanationPlaybackEnabled, currentExplanationNarration?.context == context,
      let presentation = explanationPresentation, presentation.generation == context.generation,
      let focusID = narratedPointing?.target
    else { return }
    // A pointing change owns the narration identity and the already-rendered
    // revision. Never enqueue another render or restart speech for this movement.
    onExplanationFocusStarted?(context, ExplanationPresentation(
      beatID: context.narrationID, generation: context.generation,
      document: presentation.document, focusID: focusID, notes: presentation.notes))
  }

  /// Reserve just the actual flight plus a short moment of contact. Speech
  /// and captions keep running. Multiple mentions during flight coalesce to
  /// the newest spoken part, and a finished or cancelled beat drops them all.
  func protectTeachingLanding(_ authority: SceneFocusAuthority, until deadline: TimeInterval) {
    guard teachingLanding == nil, explanationFocusIsCurrent(authority),
      let context = currentExplanationNarration?.context
    else { return }
    let delay = deadline - ProcessInfo.processInfo.systemUptime
    guard delay.isFinite, delay > 0 else { return }
    let task = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(min(delay, 0.8))) } catch { return }
      guard !Task.isCancelled, let self, let pending = self.teachingLanding else { return }
      self.teachingLanding = nil
      guard pending.latestEnd > 0, self.explanationFocusIsCurrent(authority) else { return }
      self.advanceExplanationFocus(context, revealedUTF16End: pending.latestEnd)
    }
    teachingLanding = (task, 0)
  }

  func advanceExplanationFocus(_ context: VoiceNarrationContext, revealedUTF16End: Int) {
    guard explanationPlaybackEnabled, currentExplanationNarration?.context == context,
      context.generation == generation, let visible = explanationPresentation,
      visible.generation == generation, scene == explanationCanonicalTip
    else { return }
    if let landing = teachingLanding {
      teachingLanding?.latestEnd = max(landing.latestEnd, revealedUTF16End)
      return
    }
    guard narratedPointing?.advance(to: revealedUTF16End, in: visible.document) == true else {
      return
    }
    beginExplanationFocus(context: context)
  }

  func explanationFocusIsCurrent(_ authority: SceneFocusAuthority) -> Bool {
    guard explanationPlaybackEnabled, generation == authority.generation,
      currentExplanationNarration?.context.narrationID == authority.beatID,
      explanationPresentation?.generation == authority.generation,
      narratedPointing?.target == authority.focusID,
      let document = explanationDisplayDocument
    else { return false }
    return authority.matches(document: document)
  }

  private func acceptNarrationUpdate(_ update: VoiceUtteranceUpdate) {
    if currentGuidanceSpeech?.voiceContext == update.context {
      guidanceSpeech.receive(update)
      return
    }
    guard explanationPlaybackEnabled, update.context.generation == generation,
      let current = currentExplanationNarration, current.context == update.context,
      scene == explanationCanonicalTip
    else { return }
    onExplanationNarrationEvent?(update)
    guard explanationPlaybackEnabled, update.context.generation == generation,
      currentExplanationNarration?.context == update.context
    else { return }
    onNarrationCaptionUpdate?(update)
    switch update.kind {
    case .finished:
      record("explanation.narration.engineFinished")
      finishSpokenLesson(update.context)
    case .cancelled:
      // Host Stop already revoked the context. An unexpected engine cancellation
      // has a visible, paced fallback rather than silently skipping the beat.
      startExplanationTextFallback(context: update.context, text: current.text)
    case .started: record("explanation.narration.engineStarted")
    case .range:
      advanceExplanationFocus(update.context, revealedUTF16End: update.revealedUTF16End)
      record("explanation.narration.wordProgress")
    case .enqueued: break
    }
  }

  /// Keep the focus lease through the 200 ms return flight and a short contact.
  /// A stalled board cannot block the remainder of a lesson indefinitely.
  func holdLessonCompletion(
    _ context: VoiceNarrationContext, at now: TimeInterval, writing: Bool = false
  ) -> Bool {
    guard context.generation == generation,
      currentExplanationNarration == nil || currentExplanationNarration?.context == context
    else { return false }
    if lessonHold?.owner != context { lessonHold = nil }
    if writing || lessonWritingPending() {
      let deadline = min(lessonHold?.deadline ?? .infinity, now + 24)
      lessonHold = (context, deadline, now + 0.50)
    }
    guard let hold = lessonHold else { return false }
    return now < hold.deadline && now < hold.settle
  }

  func lessonPenReleased(_ context: VoiceNarrationContext) {
    guard context.generation == generation, currentExplanationNarration?.context == context else {
      return
    }
    let now = ProcessInfo.processInfo.systemUptime
    lessonHold = (context, lessonHold?.deadline ?? .infinity, now + 0.50)
  }

  private func finishSpokenLesson(_ context: VoiceNarrationContext) {
    guard explanationPlaybackEnabled, context.generation == generation,
      currentExplanationNarration?.context == context, scene == explanationCanonicalTip
    else { return }
    if !holdLessonCompletion(context, at: ProcessInfo.processInfo.systemUptime) {
      releaseSpokenLesson(context)
      return
    }
    guard lessonCompletionTask == nil else { return }
    lessonCompletionTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
        guard !Task.isCancelled, let self, self.currentExplanationNarration?.context == context
        else { return }
        if !self.holdLessonCompletion(context, at: ProcessInfo.processInfo.systemUptime) {
          self.lessonCompletionTask = nil
          self.releaseSpokenLesson(context)
          return
        }
      }
    }
  }

  private func releaseSpokenLesson(_ context: VoiceNarrationContext) {
    guard explanationPlaybackEnabled, context.generation == generation,
      currentExplanationNarration?.context == context, scene == explanationCanonicalTip
    else { return }
    onNarrationCaptionFinished?(context)
    completeExplanationCaption(context: context)
  }

  func completeExplanationCaption(context: VoiceNarrationContext) {
    if currentGuidanceSpeech?.voiceContext == context, let currentGuidanceSpeech {
      guidanceSpeech.finishTextFallback(context: currentGuidanceSpeech)
      return
    }
    guard explanationPlaybackEnabled, context.generation == generation,
      currentExplanationNarration?.context == context, scene == explanationCanonicalTip
    else { return }
    onExplanationFocusEnded?(context)
    guard explanationPlaybackEnabled, context.generation == generation,
      currentExplanationNarration?.context == context
    else { return }
    currentExplanationNarration = nil
    narratedPointing = nil
    _ = explanationPlayback.completeNarration(context: context)
  }

  /// Called when the user explicitly chooses an editor. The accepted canonical
  /// scene remains editable; unreleased presentation and speech lose ownership.
  func endExplanationPlaybackForEditing() {
    if explanationPlaybackEnabled { stop() }
    explanationPresentation = nil
  }

  func explanationSurfaceBecameUnavailable(documentID: String) {
    guard explanationPlaybackEnabled, scenePresentedForTurn,
      explanationPresentation?.document.id == documentID
    else { return }
    stop()
    record("explanation.surface.unavailable")
  }

  private func cancelExplanationPlayback(stopSpeech: Bool) {
    drawingRecording = nil
    if replayedDrawingID != nil {
      replayedDrawingID = nil
      explanationPresentation = nil
    }
    let owned = explanationPlaybackEnabled
    unspokenPresentationID = nil
    let endedFocus = currentExplanationNarration?.context
    explanationPlaybackEnabled = false
    currentExplanationNarration = nil
    narratedPointing = nil
    explanationRenderWait?.cancel()
    explanationRenderWait = nil
    explanationRenderWaitID = nil
    explanationPlayback.invalidate()
    if owned {
      outputSceneBinding = nil
      if stopSpeech {
        onCursorCancelled?(generation)
        voice.stop()
      }
    }
    if let endedFocus { onExplanationFocusEnded?(endedFocus) }
  }

  func stop() {
    guidanceSession.pause()
    cancelActiveTurn()
  }

  private func cancelActiveTurn(
    preservingLiveGuidance: Bool = false, preservingScrollPreview: Bool = false
  ) {
    resetAutomaticTask()
    firstMarkClock = nil
    releasedVoice = nil
    clearCheckingPreview()
    nextHint = nil
    hintSource = nil
    onDismissGeneratedImage?()
    clearFollowUps(countUntapped: true)
    if !preservingScrollPreview { scrollPreview.stop() }
    if !preservingLiveGuidance { endActiveGuidanceRuntime() }
    liveVisualProofTask?.cancel()
    liveVisualProofTask = nil
    displayedGuidanceMark = nil
    guidanceSpeechTask?.cancel()
    guidanceSpeechTask = nil
    pendingGuidanceMark = nil
    currentGuidanceSpeech = nil
    pendingGuidanceLayout = nil
    presentingGuidance = false
    guidanceSpeech.cancel(generation: generation &+ 1)
    endGuidanceSceneObservation()
    guidanceLoadingTask?.cancel()
    guidanceLoadingTask = nil
    guidanceTurnToken = nil
    generation += 1
    cancelExplanationPlayback(stopSpeech: false)
    cursorFailureGeneration = nil
    guidanceTurnStage = nil
    activeGuidanceRequest = nil
    onCursorCancelled?(generation)
    invalidateCapture()
    cancelWindowPicker()
    outputSceneBinding = nil
    spatialSelector.cancel()
    turn?.cancel()
    turn = nil
    voiceStartTask?.cancel()
    voiceStartTask = nil
    voiceSessionID = nil
    voiceMode = nil
    voiceDraftGuard = nil
    voiceGuidanceContinuation = nil
    turnSpeaksAloud = false
    voice.stop()
    narrationGate.reset()
    listening = false
    pushToTalkActive = false
    microphoneLevel = 0
    voiceInputState = "Ready"
    busy = false
    state = "Ready"
    overlay.clear()
    record("turn.cancelled")
    updateBadge()
  }
  /// Manual microphone capture ends in a reviewable draft; it never submits.
  func toggleVoice() {
    if voiceMode == .manualReview, let id = voiceSessionID, listening {
      voiceStartTask?.cancel()
      voiceStartTask = nil
      voice.finishListening(id: id)
      return
    }
    beginVoiceInput(mode: .manualReview)
  }

  /// The global modifier hotkey calls these two edges. Repeated keyDown events
  /// cannot restart a held session; hover/panel focus is managed independently.
  func beginPushToTalk() {
    guard !pushToTalkActive else { return }
    beginVoiceInput(mode: .pushToTalk)
  }
  func endPushToTalk() {
    guard voiceMode == .pushToTalk, let id = voiceSessionID else { return }
    voiceStartTask?.cancel()
    voiceStartTask = nil
    if automaticRouting { spokenActions.released() }
    releasedVoice = (id, ProcessInfo.processInfo.systemUptime)
    record("ptt.released")
    voice.finishListening(id: id)
  }

  /// Lifecycle/tap loss also cancels the recognized tail after physical key
  /// release. A manual microphone session or an already submitted turn is kept.
  func cancelPushToTalk() {
    guard voiceMode == .pushToTalk || automaticTaskStatus != nil else { return }
    stop()
  }

  private func beginVoiceInput(mode: VoiceInputMode) {
    let manualStep = mode == .pushToTalk ? onManualGuidanceVoiceStart?() : nil
    let manualWorkflowToken = manualStep == nil ? nil : guidanceTurnToken
    if manualStep != nil {
      let pendingHint = nextHint
      cancelActiveTurn()
      // A spoken Continue may use the same inert hint after a fresh comparison.
      nextHint = pendingHint
      // Only semantic progress is retained. The existing voice handoff still
      // validates the exact original frame, generation, foreground and lease.
      guidanceTurnToken = manualWorkflowToken
    } else if mode == .pushToTalk, guidanceRuntime.isActive {
      cancelActiveTurn(preservingLiveGuidance: true)
      guidanceSession.pause()
      guidanceRuntime.listen()
    } else if mode == .pushToTalk, guidanceModeArmed, preparedGuidanceID != nil {
      cancelActiveTurn(preservingLiveGuidance: true)
    } else {
      stop()
    }
    if mode == .pushToTalk, guidanceRuntime.isActive { guidanceRuntime.listen() }
    if mode == .pushToTalk, guidanceModeArmed || (automaticRouting && practice == nil) {
      prepareLiveGuidanceProvider(forVoice: !guidanceRuntime.isActive)
    }
    if let manualStep {
      voiceGuidanceContinuation = ManualGuidanceVoiceContinuation(
        step: manualStep, inputGeneration: generation)
    }
    error = nil
    voiceTranscript = ""
    voiceNotice = nil
    let id = UUID()
    voiceSessionID = id
    voiceMode = mode
    voiceDraftGuard = VoiceDraftGuard(draft: input)
    record(mode == .pushToTalk ? "keyDown.ptt" : "manualVoice.started")
    if mode == .pushToTalk && automaticRouting {
      beginAutomaticInput()
      if earlyVoiceConsent(), screenGuidanceEnabled(), !guidanceRuntime.isActive,
        preparedGuidanceID == nil
      {
        _ = prepareAutomatic()
      }
    }
    if mode == .pushToTalk && canAnalyzeDuringSpeech { earlyPID = guidanceForegroundPID() }
    voice.beginInput(id: id, mode: mode)
    onCursorInputStarted?(generation)
    voiceStartTask = Task { [weak self] in
      guard let self else { return }
      do { try await self.voice.startListening(id: id) } catch {
        // Current permission/route errors are emitted by VoiceService. Released
        // or stopped startup tasks deliberately produce no late UI mutation.
      }
    }
  }

  private func acceptVoiceState(_ snapshot: VoiceInputSnapshot) {
    guard let id = snapshot.sessionID, id == voiceSessionID else { return }
    if snapshot.phase == .failed || snapshot.phase == .cancelled {
      resetAutomaticTask()
      discardEarlyVoice()
    }
    voiceInputState = snapshot.phase.label
    voiceTranscript = snapshot.transcript
    if snapshot.phase != .listening { microphoneLevel = 0 }
    listening = snapshot.phase.isActive
    pushToTalkActive = snapshot.mode == .pushToTalk && snapshot.isHeld && snapshot.phase.isActive
    state = snapshot.phase.isActive ? snapshot.phase.label : (busy ? "Thinking" : "Ready")
    updateBadge()
  }

  private func acceptVoiceTranscript(id: UUID, mode: VoiceInputMode, text: String) {
    guard voiceSessionID == id else { return }
    voiceTranscript = text
    if mode == .pushToTalk, pushToTalkActive, automaticRouting {
      let route = automaticRoute(text)
      if practice == nil { spokenActions.partial(route == .local || route == .interpret ? text : "") }
      if earlyVoiceConsent(), route == .local, let name = VoiceActionIntent.applicationName(text),
        TaskWebsite.known(name: name, goal: text) == nil {
        taskRunner?.discardPreview()
        prepareAutomatic().consider(text, missingApp: name)
      } else if earlyVoiceConsent(), route == .interpret, screenGuidanceEnabled(),
        preparation != nil || canInspectWorkspace(text) || text.split(separator: " ").count >= 4
      {
        // Keep the shared handshake available while short speech fragments
        // are still ambiguous. Only start a separate speculative planner
        // when it actually has enough information to inspect or decide.
        let prepared = prepareAutomatic()
        if canInspectWorkspace(text), let pid = taskOrigin, guidanceForegroundPID() == pid {
          prepared.consider(nil)
          automaticRunner(prepared).prepare(goal: text, pid: pid) { await prepared.ready() }
        } else {
          taskRunner?.discardPreview()
          prepared.consider(text)
        }
      } else {
        taskRunner?.discardPreview()
        preparation?.consider(nil)
      }
      guard route == .guide else {
        if earlyFrame != nil { discardEarlyVoice() }
        return
      }
      if earlyPID == nil && canAnalyzeDuringSpeech { earlyPID = guidanceForegroundPID() }
      if screenGuidanceEnabled() { prepareLiveGuidanceProvider() }
    }
    if mode == .pushToTalk, pushToTalkActive, earlyPID != nil {
      considerEarlyVoice(text, id: id)
    }
    guard mode == .manualReview else { return }
    guard
      let replacement = voiceDraftGuard?.replacement(
        mode: mode, transcript: text, currentDraft: input)
    else {
      voiceStartTask?.cancel()
      voiceSessionID = nil
      voiceMode = nil
      voice.cancelInput()
      listening = false
      pushToTalkActive = false
      microphoneLevel = 0
      voiceInputState = "Ready"
      state = busy ? "Thinking" : "Ready"
      notice = "Your typed edit was kept. Speech input stopped."
      updateBadge()
      return
    }
    input = replacement
  }

  private func completeVoiceInput(_ completion: VoiceInputCompletion) {
    guard voiceSessionID == completion.sessionID else { return }
    // Any unclaimed voice handshake (local shortcut, empty input, or an
    // abandoned route) has no reason to linger after the final transcript.
    defer { takeVoicePreparation()?.close() }
    let indexedField = canAnalyzeDuringSpeech && earlyPID == guidanceForegroundPID()
      ? heldIndex.flatMap { frame, index in
        index.target(for: VoiceGoal.core(completion.transcript, partial: false)).map { (frame, $0) }
      } : nil
    let release = releasedVoice.flatMap { $0.id == completion.sessionID ? $0.time : nil }
    releasedVoice = nil
    let preparedText = canAnalyzeDuringSpeech && earlyPID == guidanceForegroundPID() ? heldText : nil
    let early = takeEarlyVoice(completion)
    let continuation = voiceGuidanceContinuation
    voiceGuidanceContinuation = nil
    voiceSessionID = nil
    voiceMode = nil
    voiceStartTask = nil
    listening = false
    pushToTalkActive = false
    microphoneLevel = 0
    voiceInputState = "Ready"
    state = "Ready"
    guard !completion.transcript.isEmpty else {
      resetAutomaticTask()
      if guidanceRuntime.isActive {
        guidanceRuntime.wait()
        receiveLiveGuidanceDirty(reason: "emptyFollowup")
      } else {
        endActiveGuidanceRuntime()
      }
      notice =
        "No speech was captured. Hold Control+Option until Listening appears, then speak and release."
      voiceNotice = notice
      updateBadge()
      return
    }
    if completion.mode.submitsOnCompletion {
      record(completion.isFinal ? "ptt.finalTranscript" : "ptt.recognizedTailDeadline")
      if let continuation,
        continueManualGuidanceVoice(
          continuation, transcript: completion.transcript,
          foregroundPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
          now: ProcessInfo.processInfo.systemUptime)
      {
        return
      }
      let route = automaticRouting ? automaticRoute(completion.transcript) : .ordinary
      if automaticRouting, route != .ordinary, route != .guide {
        early?.cancel()
        if route != .restricted, preparation == nil, preparedGuidanceID != nil {
          _ = prepareAutomatic(consumeVoicePreparation: true)
        }
        performAutomatic(completion.transcript, route: route, final: completion.isFinal, voiceOnly: true)
        return
      }
      submitVoiceQuestion(
        completion.transcript, early: early, preparedText: preparedText,
        indexedField: indexedField, forceGuide: route == .guide)
      if let release, activeGuidanceRequest != nil {
        firstMarkClock = (generation, release)
      }
    } else {
      notice = "Transcript ready. Review the draft and send when ready."
      updateBadge()
    }
  }

  /// Preserve the typed draft. Ordinary voice questions omit selected files,
  /// memory and screen evidence. Screen help requests a fresh capture.
  func submitVoiceQuestion(
    _ transcript: String, early: EarlyVoiceGuidance? = nil,
    preparedText: GuidanceNavigationText? = nil,
    indexedField: (ScreenEvidence, ProviderTarget)? = nil, forceGuide: Bool = false
  ) {
    resetAutomaticTask()
    send(
      textOverride: transcript, voiceOnly: true, speakAloud: true, early: early,
      preparedText: preparedText, indexedField: indexedField, forceGuide: forceGuide)
  }

  /// Returns true when an exact spoken continuation was handled, including a
  /// disabled/stale refusal. Such a refusal must never become a new chat turn.
  @discardableResult func continueManualGuidanceVoice(
    _ continuation: ManualGuidanceVoiceContinuation, transcript: String,
    foregroundPID: pid_t?, now: TimeInterval
  ) -> Bool {
    guard ManualGuidanceVoiceContinuation.isContinueCommand(transcript) else { return false }
    guard screenGuidanceEnabled() else {
      notice = "Screen guidance is disabled. Enable it before continuing this guide."
      voiceNotice = notice
      updateBadge()
      return true
    }
    guard
      let next = continuation.nextRequest(
        transcript: transcript, generation: generation, evidence: evidence,
        foregroundPID: foregroundPID, now: now)
    else {
      notice = "That guidance step changed or expired. Ask for a fresh guide on this screen."
      voiceNotice = notice
      updateBadge()
      return true
    }

    guard next.selectedScope.map(ownsSelectedGuidanceScope) ?? true else {
      notice = "The selected area changed. Choose a screen before continuing this guide."
      voiceNotice = notice
      return true
    }
    if let token = guidanceTurnToken, guidanceSession.owns(token) {
      do { try guidanceSession.observeAction(token: token, kind: .manualContinue) } catch {
        showError(error)
        return true
      }
    }
    record("guidance.voiceContinue.requested")
    send(
      textOverride: guidanceContinuationText(
        request: continuation.step.request, next: next, observation: .explicitContinue),
      voiceOnly: true, speakAloud: next.speakAloud, guidanceRequest: next,
      expectedGuidanceForegroundPID: continuation.step.evidence.foregroundPID,
      transcriptText: transcript, continuingWorkflow: true, preview: nextHint)
    return true
  }
  private func invalidateCapture() {
    revokeEarlyVoice()
    activeEarly = nil
    captureGate.invalidate()
    captureTask?.cancel()
    captureTask = nil
  }
  /// Display rearrangement changes the coordinate authority even if an older
  /// screenshot is young and its former foreground application is still active.
  func invalidateScreenEvidence() {
    scrollPreview.stop()
    if let scope = guidanceSceneScope {
      guidanceSceneDidChange(scope: scope, reason: .displayChanged)
      record("capture.displayTopologyInvalidated")
      return
    }
    invalidateCapture()
    explicitManualEvidence = nil
    selectedCaptureSelectionID = nil
    cancelWindowPicker()
    spatialSelector.cancel()
    if evidence != nil {
      evidence = nil
      selectedContext = ""
      contextTitle = ""
    }
    overlay.clear()
    record("capture.displayTopologyInvalidated")
  }
  @discardableResult private func beginContextSelection() -> UInt64 {
    scrollPreview.stop()
    if activeGuidanceRequest?.selectedScope != nil
      || voiceGuidanceContinuation?.step.request.selectedScope != nil
    {
      stop()
    }
    invalidatedManualGuidanceScope = false
    invalidateCapture()
    explicitManualEvidence = nil
    selectedCaptureSelectionID = nil
    cancelWindowPicker()
    spatialSelector.cancel()
    evidence = nil
    selectedContext = ""
    selectedContextIsScreenDerived = false
    contextTitle = ""
    overlay.clear()
    return captureGate.generation
  }
  func observe() { performCapture() }
  func performCapture(region: CGRect? = nil, window: CaptureWindow? = nil, strokes: String = "") {
    let token = beginContextSelection()
    let foreground = NSWorkspace.shared.frontmostApplication
    let previous = NSRunningApplication(processIdentifier: lastExternalPID)
    let app = foreground?.bundleIdentifier == Bundle.main.bundleIdentifier ? previous : foreground
    let screens = Dictionary(
      uniqueKeysWithValues: NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, CGRect)? in
        guard
          let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber
        else { return nil }
        return (number.uint32Value, screen.frame)
      })
    let displayID = selectedDisplay
    state = "Observing"
    updateBadge()
    captureTask = Task { [weak self] in
      guard let self else { return }
      do {
        let frame = try await capture.capture(
          displayID: displayID, foregroundPID: window?.pid ?? app?.processIdentifier ?? 0,
          foregroundName: window?.appName ?? app?.localizedName ?? "Desktop", region: region,
          windowID: window?.id, screens: screens)
        guard publishSelectedCapture(frame, token: token, strokes: strokes) else { return }
        notice = "One screen frame selected. It will be sent with your next question."
        state = "Ready"
        captureTask = nil
        updateBadge()
      } catch {
        guard captureGate.permits(token, cancelled: Task.isCancelled) else { return }
        state = "Ready"
        captureTask = nil
        updateBadge()
        if !(error is CancellationError) { showError(error) }
      }
    }
  }
  /// Single publication boundary for the host's explicit capture result. A
  /// cancelled or replaced selection cannot restore old screen authority.
  @discardableResult func publishSelectedCapture(
    _ frame: ScreenEvidence, token: UInt64, strokes: String = ""
  ) -> Bool {
    guard captureGate.permits(token, cancelled: Task.isCancelled) else { return false }
    explicitManualEvidence = ScreenEvidenceIdentity(frame)
    selectedCaptureSelectionID = UUID()
    invalidatedManualGuidanceScope = false
    evidence = frame
    if !strokes.isEmpty {
      selectedContext = "User-drawn spatial context (normalized top-left points): " + strokes
      selectedContextIsScreenDerived = true
    }
    if selectedContext.isEmpty { contextTitle = "Screen: \(frame.foregroundName)" }
    return true
  }
  func clearContext() {
    invalidatedManualGuidanceScope = false
    _ = beginContextSelection()
    if state == "Observing" {
      state = "Ready"
      updateBadge()
    }
  }
  func sample(_ type: String) {
    do {
      stop()
      snapshotUndo()
      scene =
        type == "motor"
        ? try BuiltInLessons.motor()
        : type == "lever" ? BuiltInLessons.lever() : BuiltInLessons.circuit()
      playTime = 0
      section = "Notebook"
      seekRevision += 1
      onOpen?()
      notice = "Built-in example • local interactive lesson"
    } catch { showError(error) }
  }
  func newNotebook() {
    stop()
    snapshotUndo()
    scene = SceneDocument(title: "Untitled notebook", width: 900, height: 560)
    section = "Notebook"
    playTime = 0
    seekRevision += 1
    onOpen?()
  }
  func snapshotUndo() {
    if let scene {
      undoStack.append(scene)
      if undoStack.count > 50 { undoStack.removeFirst() }
    }
    redoStack.removeAll()
  }
  func undo() {
    guard var previous = undoStack.popLast() else { return }
    if let scene {
      redoStack.append(scene)
      previous.revision = scene.revision + 1
    }
    scene = previous
  }
  func redo() {
    guard var next = redoStack.popLast() else { return }
    if let scene {
      undoStack.append(scene)
      next.revision = scene.revision + 1
    }
    scene = next
  }
  func editNode(id: String, text: String? = nil, x: Double? = nil, y: Double? = nil) {
    guard var document = scene, let index = document.nodes.firstIndex(where: { $0.id == id }) else {
      return
    }
    if let text {
      snapshotUndo()
      document.nodes[index].text = String(text.prefix(8000))
    }
    if let x {
      document.nodes[index].x = x
      document.nodes[index].bindings.removeValue(forKey: "x")
    }
    if let y {
      document.nodes[index].y = y
      document.nodes[index].bindings.removeValue(forKey: "y")
    }
    document.revision += 1
    do { scene = try document.validated() } catch { showError(error) }
  }
  func addText() {
    guard var document = scene else { return }
    snapshotUndo()
    document.nodes.append(
      SceneNode(
        id: UUID().uuidString, kind: .text, x: 40, y: 40, width: 340, height: 90, text: "Your note",
        color: "#2458A6", fontSize: 22))
    document.revision += 1
    scene = document
    selectedNodeID = document.nodes.last?.id
  }
  func setParameter(_ name: String, value: Double) {
    guard var document = scene else { return }
    document.parameters[name]?.value = value
    document.revision += 1
    scene = document
  }
  func saveScene() {
    guard let scene, let store else { return }
    Task {
      do {
        _ = try await store.saveRecord(
          id: scene.id, kind: "notebook", title: scene.title,
          body: scene.nodes.map(\.text).joined(separator: " "), payload: JSONEncoder().encode(scene)
        )
        notice = "Notebook saved in Library."
        await reload()
      } catch { showError(error) }
    }
  }
  @discardableResult func openRecord(_ record: StoredRecord) -> Task<Void, Never>? {
    if record.kind == "guidance" {
      newConversation()
      let expectedGeneration = generation
      return Task {
        do {
          try await guidanceSession.restore(
            record: record,
            stillCurrent: { [weak self] in
              self?.generation == expectedGeneration
            })
          guard generation == expectedGeneration else { return }
          section = "Companion"
          onOpen?()
        } catch {
          guard generation == expectedGeneration, !(error is CancellationError) else { return }
          showError(error)
        }
      }
    }
    if record.kind == "conversation" {
      newConversation()
      let expectedGeneration = generation
      let emptyConversationID = conversationID
      return Task {
        do {
          // Library rows are snapshots. Read the latest payload and reject a
          // deleted item instead of restoring transcript bytes from a stale row.
          var latest = record
          if let store { latest = try await store.record(id: record.id) }
          try Task.checkCancellation()
          guard generation == expectedGeneration, conversationID == emptyConversationID else {
            return
          }
          guard latest.kind == "conversation", let data = latest.payload else {
            throw StoreError.invalidValue("The saved conversation has no readable transcript.")
          }
          let lines = try await DrawingReplay.restoreTranscript(data)
          try Task.checkCancellation()
          guard generation == expectedGeneration, conversationID == emptyConversationID else {
            return
          }
          conversationID = latest.id
          messages = lines
          section = "Companion"
        } catch {
          guard generation == expectedGeneration, conversationID == emptyConversationID,
            !(error is CancellationError)
          else { return }
          showError(error)
        }
      }
    }
    if record.kind == "notebook", let data = record.payload {
      do {
        let document = try JSONDecoder().decode(SceneDocument.self, from: data).validated()
        stop()
        scene = document
        section = "Notebook"
        playTime = 0
        seekRevision += 1
        onOpen?()
      } catch { showError(error) }
    } else {
      memoryTitle = record.title
      memoryBody = record.body
      section = "Memory"
    }
    return nil
  }
  @discardableResult func deleteRecord(_ id: String) -> Task<Void, Never>? {
    guard let store else { return nil }
    if records.contains(where: { $0.id == id && $0.kind == "guidance" })
      || guidanceSession.workflow?.id.uuidString == id
    {
      if guidanceSession.workflow?.id.uuidString == id {
        stop()
        guidanceWorkflowCapture = nil
      }
      return Task {
        do {
          try await guidanceSession.delete(id: id)
          await reload()
        } catch { showError(error) }
      }
    }
    let isConversation =
      id == conversationID || records.contains(where: { $0.id == id && $0.kind == "conversation" })
    // Detach the active transcript before yielding. Any already queued save is
    // either removed by this deletion or rejected by its durable tombstone.
    if id == conversationID { newConversation() }
    return Task {
      do {
        if isConversation {
          try await store.deleteConversation(id: id)
        } else {
          try await store.deleteRecord(id: id)
        }
        await reload()
      } catch { showError(error) }
    }
  }
  func saveMemory() {
    guard let store, !memoryTitle.isEmpty else { return }
    Task {
      do {
        _ = try await store.saveRecord(kind: "memory", title: memoryTitle, body: memoryBody)
        notice = "Memory saved. Select it explicitly to include it in a question."
        memoryTitle = ""
        memoryBody = ""
        await reload()
      } catch { showError(error) }
    }
  }
  func useRecord(_ record: StoredRecord) {
    clearContext()
    selectedContext = "Saved \(record.kind): \(record.title)\n\(record.body)"
    contextTitle = record.title
    section = "Companion"
  }
  func persistConversation() async {
    guard let store, !messages.isEmpty else { return }
    // Capture one immutable transcript before the actor hop. Reopening another
    // conversation while this save completes cannot change its destination ID.
    let id = conversationID
    let lines = messages
    do {
      let saved = try await store.saveConversation(
        id: id, title: String(lines.first?.text.prefix(90) ?? "Conversation"),
        body: lines.map(\.text).joined(separator: "\n"), encoding: lines)
      if saved == nil, conversationID == id {
        notice = "This conversation was deleted. Start a new chat to save another conversation."
      }
      await reload()
    } catch {
      if conversationID == id { showError(error) }
    }
  }

  /// A new chat has a new persistence identity. Independent notebook content
  /// remains available, while the previous chat's attachments lose authority.
  func newConversation() {
    stop()
    guidanceSession.detach()
    guidanceWorkflowCapture = nil
    clearContext()
    conversationID = UUID().uuidString
    messages = []
    input = ""
    error = nil
    notice = nil
    section = "Companion"
  }
  func importFile() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    let token = beginContextSelection()
    captureTask = Task { [weak self] in
      guard let self else { return }
      do {
        let context = try await Task.detached {
          try FileContextReader().read(url: url, allowedRoot: url.deletingLastPathComponent())
        }.value
        guard captureGate.permits(token, cancelled: Task.isCancelled) else { return }
        selectedContext = context.chunks.map { "\($0.citation):\n\($0.text)" }.joined(
          separator: "\n")
        contextTitle = url.lastPathComponent
        notice = "Selected file context is ready for your next question."
        section = "Companion"
        captureTask = nil
      } catch {
        guard captureGate.permits(token, cancelled: Task.isCancelled) else { return }
        captureTask = nil
        if !(error is CancellationError) { showError(error) }
      }
    }
  }
  func exportScene() {
    guard let scene else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = scene.title + ".json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(scene).write(to: url, options: .atomic)
      notice = "Editable document exported."
    } catch { showError(error) }
  }
  func exportLibrary() {
    guard let store else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "OpenCompanion-library.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    Task {
      do {
        try await store.exportData().write(to: url, options: .atomic)
        notice = "Library exported without credentials."
      } catch { showError(error) }
    }
  }
  func exportDiagnostics() {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "OpenCompanion-diagnostics.json"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do {
      let data = try JSONSerialization.data(
        withJSONObject: [
          "appVersion": "0.1.0", "architecture": "arm64", "trace": trace,
          "note": "Monotonic host events; no acoustic or display-sensor measurements.",
        ], options: [.prettyPrinted, .sortedKeys])
      try data.write(to: url, options: .atomic)
    } catch { showError(error) }
  }
  func updateBadge() { badge?.contentView = NSHostingView(rootView: CompanionBadge(state: state)) }
  func showBadge() { onCompanionRequested?() }
}

actor ReceiptFlag {
  var value = false
  func mark() { value = true }
}

extension AppModel {
  func enqueueJob(_ instruction: String, interval: Int) {
    guard let store else { return }
    Task {
      do {
        if interval > 0 {
          try await store.saveRoutine(
            Routine(
              title: String(instruction.prefix(80)), instruction: instruction,
              scope: "reasoning-only", interval: Double(interval), nextRunAt: Date(),
              missedRunPolicy: .runOnce))
        } else {
          _ = try await store.enqueueJob(
            instruction: instruction, scope: "reasoning-only", retryClass: .idempotent,
            retryBudget: 1)
        }
        startJobs()
        await runner.refresh()
        await reload()
      } catch { showError(error) }
    }
  }
  func startJobs() {
    guard let store else { return }
    runner.start(
      store: store,
      executor: { [weak self] job in
        guard let self else { throw CancellationError() }
        return try await self.executeJob(job)
      }, onChange: { [weak self] jobs in self?.jobs = jobs },
      onError: { [weak self] error in self?.showError(error) })
  }
  func executeJob(_ job: DurableJob) async throws -> Data {
    let collector = JobOutputCollector()
    let messages = [ChatLine(role: "user", text: job.instruction)]
    let callback: @Sendable (ProviderUnit) async throws -> Void = { unit in
      await collector.append(unit)
    }
    if providerMode == "ChatGPT via Codex" {
      try await CodexProvider().stream(
        executable: codexPath, model: codexModel, messages: messages, context: "", image: nil,
        scene: nil, onUnit: callback)
    } else {
      try await provider.stream(
        configuration: configuration, key: apiKey, messages: messages, context: "", image: nil,
        scene: nil, onUnit: callback)
    }
    let output = await collector.text
    guard !output.isEmpty else {
      throw ProviderError.message("Job completed without a textual result.")
    }
    if let store {
      _ = try await store.saveRecord(
        kind: "job-result", title: String(job.instruction.prefix(90)), body: output)
    }
    return Data(output.utf8)
  }
  func cancelJob(_ id: String) {
    Task {
      do {
        try await runner.cancel(jobID: id)
        await reload()
      } catch { showError(error) }
    }
  }
  func viewJobResult(_ data: Data) {
    messages.append(ChatLine(role: "assistant", text: String(decoding: data, as: UTF8.self)))
    section = "Companion"
  }
}
actor JobOutputCollector {
  var text = ""
  func append(_ unit: ProviderUnit) { if let part = unit.text { text += part + "\n\n" } }
}

extension AppModel {
  func chooseRegion(_ mode: SpatialSelectionMode) {
    guard
      let screen = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
          == selectedDisplay
      }) ?? NSScreen.main
    else { return }
    let token = beginContextSelection()
    captureTask = Task { [weak self] in
      guard let self else { return }
      if let selection = await spatialSelector.choose(screen: screen, mode: mode) {
        guard captureGate.permits(token, cancelled: Task.isCancelled) else { return }
        let encoded = selection.normalizedStrokes.map { $0.map { [Double($0.x), Double($0.y)] } }
        let data = try? JSONSerialization.data(withJSONObject: encoded)
        performCapture(
          region: mode == .region ? selection.rect : nil,
          strokes: data.map { String(decoding: $0, as: UTF8.self) } ?? "")
      }
    }
  }
  /// Dismissing enumeration must not cancel an already selected capture or
  /// erase evidence the user deliberately retained for a question.
  func cancelWindowPicker() {
    windowPickerRequestID = nil
    windowPickerTask?.cancel()
    windowPickerTask = nil
    if showingWindowPicker { showingWindowPicker = false }
  }
  func chooseWindow(host: CapturePickerHost = .workspace) {
    cancelWindowPicker()
    windowPickerHost = host
    let requestID = UUID()
    windowPickerRequestID = requestID
    windowPickerTask = Task { [weak self] in
      guard let self else { return }
      do {
        let windows = try await capture.windows()
        guard !Task.isCancelled, windowPickerRequestID == requestID else { return }
        captureWindows = windows
        showingWindowPicker = true
        windowPickerRequestID = nil
        windowPickerTask = nil
      } catch {
        guard !Task.isCancelled, windowPickerRequestID == requestID else { return }
        windowPickerRequestID = nil
        windowPickerTask = nil
        if !(error is CancellationError) { showError(error) }
      }
    }
  }
  func renameScene(_ title: String) {
    guard var document = scene else { return }
    document.title = String(title.prefix(200))
    document.revision += 1
    scene = document
  }
}

extension AppModel {
  func addStroke(_ points: [Point2D]) {
    guard var document = scene, points.count >= 2, points.count <= 8192 else { return }
    snapshotUndo()
    document.nodes.append(
      SceneNode(
        id: UUID().uuidString, kind: .path, color: "#2458A6", strokeWidth: 3, points: points))
    document.revision += 1
    do { scene = try document.validated() } catch { showError(error) }
  }
}

extension AppModel {
  func revokeEarlyVoice() {
    taskRunner?.discardPreview()
    preparation?.consider(nil)
    discardEarlyVoice()
    activeEarly?.cancel()
  }

  private func discardEarlyVoice() {
    earlyVoice?.cancel()
    earlyVoice = nil
    indexTask?.cancel()
    indexTask = nil
    heldIndex = nil
    heldText = nil
    earlyFrame?.cancel()
    earlyFrame = nil
    earlyAttempts = 0
    earlyPID = nil
  }

  private var canAnalyzeDuringSpeech: Bool {
    (automaticRouting || guidanceModeArmed) && screenGuidanceEnabled() && earlyVoiceConsent()
      && !guidanceRuntime.isActive && voiceGuidanceContinuation == nil
      && explicitManualEvidence == nil && selectedCaptureSelectionID == nil
      && !invalidatedManualGuidanceScope && selectedContext.isEmpty
      && (providerMode == "ChatGPT via Codex" || responseStream != nil)
  }

  // Take a private snapshot without changing focus, hiding windows, requesting
  // permissions, publishing evidence or starting an interaction lease.
  private func heldFrame(goal: String, pid: pid_t) async throws -> ScreenEvidence {
    try Task.checkCancellation()
    guard canAnalyzeDuringSpeech, pushToTalkActive, guidanceForegroundPID() == pid
    else { throw CancellationError() }
    if let acquire = automaticGuidanceCapture {
      return try await acquire(.init(prompt: goal), generation, captureGate.generation, pid)
    }
    guard CGPreflightScreenCaptureAccess(), pid != ProcessInfo.processInfo.processIdentifier,
      let app = NSRunningApplication(processIdentifier: pid) else { throw CancellationError() }
    let screens = Dictionary(uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
      (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
        .map { ($0.uint32Value, screen.frame) }
    })
    guard let display = screens.first(where: { $0.value.contains(NSEvent.mouseLocation) })?.key
    else { throw CancellationError() }
    return try await capture.capture(
      displayID: display, foregroundPID: pid, foregroundName: app.localizedName ?? "Application",
      screens: screens, fastGuidance: true)
  }

  private func considerEarlyVoice(_ text: String, id: UUID) {
    guard !text.isEmpty else { return }
    let policy = ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true)
    guard canAnalyzeDuringSpeech, policy.permitsScreenEvidence,
      policy.route != .notebook, policy.route != .picture, !ResponsePolicy.isExplicitTextOnly(text),
      let pid = earlyPID, pid == guidanceForegroundPID()
    else { discardEarlyVoice(); return }
    let goal = VoiceGoal.core(text, partial: true)
    guard earlyVoice?.goal != goal else { return }
    earlyVoice?.cancel()
    earlyVoice = nil
    guard goal.split(separator: " ").count >= 2, earlyAttempts < 2 else { return }
    if earlyFrame == nil {
      let snapshot = Task { try await self.heldFrame(goal: goal, pid: pid) }
      earlyFrame = snapshot
      // This private text index carries no action permission. Reuse it only
      // for byte-identical fresh pixels, with fresh native control metadata.
      indexTask = Task { [weak self] in
        guard let frame = try? await snapshot.value, !Task.isCancelled,
          let text = await GuidanceNavigationVerifier.read(
            frame.image, width: frame.imageWidth, height: frame.imageHeight),
          !Task.isCancelled, self?.voiceSessionID == id else { return }
        self?.heldText = text
        self?.record("guidance.hold.textReady")
        var indexed = frame
        indexed.navigationText = text
        let index = await VisibleFormIndex.build(indexed)
        guard !Task.isCancelled, self?.voiceSessionID == id else { return }
        self?.heldIndex = (frame, index)
        self?.record("guidance.index.ready")
      }
    }
    guard let capture = earlyFrame, VoiceGoal.hasSubject(goal) else { return }
    let draft = EarlyVoiceGuidance(goal: goal, session: id)
    earlyVoice = draft
    draft.work = Task { [weak self, weak draft] in
      guard let draft else { return }
      defer { draft.channel.continuation.finish() }
      do {
        // Avoid uploading each recognition revision. A trailing request for
        // step-by-step presentation leaves the substantive goal unchanged.
        let trailingWords = VoiceGoal.clean(text).count - goal.count
        try await Task.sleep(for: .milliseconds(trailingWords >= 5 ? 70 : 420))
        let frame = try await capture.value
        await self?.guidanceWarmTask?.value
        try Task.checkCancellation()
        guard let self, self.earlyVoice === draft, self.voiceSessionID == id,
          self.pushToTalkActive, self.canAnalyzeDuringSpeech,
          self.guidanceForegroundPID() == pid, frame.foregroundPID == pid,
          frame.windowID == nil, frame.capturedWindowBounds == nil,
          self.automaticGuidanceCapture != nil || frame.screenRect.contains(NSEvent.mouseLocation),
          (0..<15).contains(ProcessInfo.processInfo.systemUptime - frame.capturedAt),
          !frame.image.isEmpty, DirectGuidance.target(for: goal, in: frame) == nil
        else { return }
        let input = ReasoningTurnInput(
          messages: [ChatLine(role: "user", text: goal)], context: frame.semanticText,
          image: frame.image, scene: nil,
          responsePolicy: .resolve(text: goal, screenGuidanceEnabled: true, explicitGuidance: true))
        guard input.responsePolicy.route == .screenGuidance, input.responsePolicy.permitsScreenEvidence
        else { return }
        draft.frame = frame
        draft.submitted = true
        self.earlyAttempts += 1
        self.record("guidance.early.submitted")
        let sink = draft.channel.continuation
        let collect: @Sendable (ProviderUnit) async throws -> Void = { unit in
          try Task.checkCancellation()
          guard case .enqueued = sink.yield(unit) else { throw CancellationError() }
        }
        if let stream = self.responseStream {
          try await stream(input, collect, { _ in })
        } else {
          // Transfer the prepared transport exclusively to this draft. A
          // correction or a new turn must never share an in-flight request.
          let warmID = self.preparedGuidanceID
          draft.provider = self.warmGuidanceProvider
          self.warmGuidanceProvider = CodexProvider()
          self.guidanceWarmTask = nil
          self.preparedGuidanceID = nil
          try await draft.provider.stream(
            executable: self.codexPath, model: self.codexModel, messages: input.messages,
            context: input.context, image: input.image, scene: nil,
            guidanceModel: self.guidanceModelPreference,
            onRouting: { [weak draft] selection in await draft?.receive(selection) },
            onTiming: { [weak self] event in
              if event.stage == .turnSubmitted { await self?.record("guidance.early.transportSent") }
            },
            onUnit: collect, responsePolicy: input.responsePolicy, guidanceSessionID: warmID)
        }
      } catch {
        // The normal post-release request remains available.
      }
    }
  }

  private func takeEarlyVoice(_ completion: VoiceInputCompletion) -> EarlyVoiceGuidance? {
    defer { discardEarlyVoice() }
    guard canAnalyzeDuringSpeech, let draft = earlyVoice, draft.submitted,
      draft.session == completion.sessionID, earlyPID == guidanceForegroundPID(),
      VoiceGoal.core(completion.transcript, partial: false) == draft.goal
    else { return nil }
    earlyVoice = nil
    return draft
  }

  private func admitEarlyVoice(
    _ draft: EarlyVoiceGuidance, frame: ScreenEvidence, generation owner: UInt64,
    handler: @Sendable (ProviderUnit) async throws -> Void, planningOnly: Bool
  ) async throws -> Bool {
    guard let old = draft.frame, earlyVoiceConsent(),
      await VoiceTargetRebind.sameScene(original: old, refreshed: frame)
    else { return false }
    var admitted = false
    for await unit in draft.channel.stream {
      try Task.checkCancellation()
      guard owner == generation, guidanceModeArmed, screenGuidanceEnabled(),
        !guidanceRuntime.isDirty, guidanceForegroundPID() == frame.foregroundPID
      else { throw CancellationError() }
      guard earlyVoiceConsent(), ScreenEvidenceIdentity(frame).matches(evidence) else { break }
      if unit.type == "lookahead" && admitted {
        if let rebound = try? await EarlyVoiceGuidance.rebound(unit, from: old, to: frame) {
          try await handler(rebound)
        }
      } else if unit.type == "target" {
        guard let rebound = try? await EarlyVoiceGuidance.rebound(unit, from: old, to: frame),
          earlyVoiceConsent() else { break }
        if let routing = draft.routing {
          acceptModelRouting(routing, generation: owner, policy: responsePolicy)
        }
        try await handler(rebound)
        guard acceptedGuidanceTarget else { throw CancellationError() }
        if !admitted && !planningOnly { record("guidance.early.confirmed") }
        admitted = true
      } else if !admitted {
        // Ambiguity, narration and completion need the full final request.
        break
      }
    }
    try Task.checkCancellation()
    return admitted
  }
}

extension AppModel {
  private func automaticRoute(_ text: String) -> AutomaticRequest {
    if guidanceRuntime.isActive, GuidanceFollowupContext.isShortContinuation(text) { return .guide }
    let policy = ResponsePolicy.resolve(text: text, screenGuidanceEnabled: screenGuidanceEnabled(),
      inNotebook: notebookContextIsVisible, hasNotebook: scene != nil,
      hasPreviousTopic: messages.contains { $0.role == "user" })
    return AutomaticRequest.route(text, policy: policy)
  }

  private func beginAutomaticInput() {
    let pid = guidanceForegroundPID()
    taskOrigin = pid == ProcessInfo.processInfo.processIdentifier ? lastExternalPID : pid
    spokenActions.begin()
  }

  private func prepareAutomatic(consumeVoicePreparation: Bool = false) -> AutomaticPreparation {
    if let preparation { return preparation }
    let prepared = consumeVoicePreparation && providerMode == "ChatGPT via Codex"
      ? takeVoicePreparation() : nil
    let planner = providerMode == "ChatGPT via Codex"
      ? DynamicPlanner(codex: prepared?.provider ?? CodexProvider(), executable: codexPath,
          model: codexModel, guidanceModel: guidanceModelPreference, sessionID: prepared?.id ?? UUID())
      : DynamicPlanner(provider: provider, configuration: configuration, key: apiKey)
    let value = AutomaticPreparation(practice?.planner ?? planner, prepared: prepared?.ready)
    preparation = value
    return value
  }

  private func canInspectWorkspace(_ text: String) -> Bool {
    AutomaticRequest.referencesWorkspace(text) && screenGuidanceEnabled()
      && explicitManualEvidence == nil && !invalidatedManualGuidanceScope
      && selectedCaptureSelectionID == nil && selectedContext.isEmpty
  }

  private func automaticRunner(_ preparation: AutomaticPreparation) -> DynamicTaskRunner {
    if let taskRunner { return taskRunner }
    let owner = generation
    let runner = practice?.runner ?? DynamicTaskRunner(planner: preparation.planner, capture: { [weak self] pid, bounds in
      guard let self, self.generation == owner, self.screenGuidanceEnabled() else {
        throw CancellationError()
      }
      return try await self.taskCapture.capture(pid: pid, bounds: bounds)
    })
    taskRunner = runner
    return runner
  }

  private func performAutomatic(
    _ text: String, route: AutomaticRequest, final: Bool, voiceOnly: Bool, inspectAfterLookup: Bool = false
  ) {
    let owner = generation
    let origin = taskOrigin
    error = nil
    busy = true
    state = "Working"
    automaticTaskStatus = "Understanding your request"
    updateBadge()
    onCursorResponseStarted?(owner, false)
    turn = Task { [weak self] in
      guard let self, self.generation == owner else { return }
      do {
        if route == .restricted {
          self.finishSpokenAction("I can explain this, but I won’t delete items, run commands or change security permissions.")
          return
        }
        if let practice = self.practice {
          let media = practice.permitsMedia(text) && (route == .local || (route == .interpret && inspectAfterLookup))
          guard origin == practice.pid, media || (route == .interpret && self.canInspectWorkspace(text)) else {
            throw VoiceDesktopFailure("The practice request left its permitted route.")
          }
        }
        let local = route == .local
        if local, final, !VoiceActionIntent.prefersWebsite(text), try await self.spokenActions.canResolve(text) {
          try Task.checkCancellation()
          guard self.generation == owner else { return }
          if !VoiceActionIntent.hasExplicitOpen(text) && VoiceShortcutAction.name(text) == nil {
            try await self.restoreTaskFocus(origin, owner: owner)
            guard self.guidanceForegroundPID() == origin else { throw CancellationError() }
            self.spokenActions.begin()
          }
          self.automaticTaskStatus = "Working on your request"
          self.spokenActions.finish(text, final: true)
          return
        }
        let preparation = self.prepareAutomatic()
        var first: DynamicDecision
        let requestedApp = local ? VoiceActionIntent.applicationName(text) : nil
        if let name = requestedApp, let homepage = TaskWebsite.known(name: name, goal: text) {
          first = .open(name, homepage: homepage)
        } else if inspectAfterLookup || (requestedApp == nil && self.canInspectWorkspace(text)) {
          if !self.earlyVoiceConsent() { self.taskRunner?.discardPreview() }
          await preparation.ready()
          first = .inspect
        } else {
          self.taskRunner?.discardPreview()
          first = try await preparation.initial(text, permitPreview: self.earlyVoiceConsent())
        }
        try Task.checkCancellation()
        guard self.generation == owner else { return }
        if let requestedApp {
          guard case .open(_, let homepage) = first, !homepage.isEmpty else {
            throw VoiceDesktopFailure("I couldn't find an installed app or identify its official website. Say the website address.")
          }
          guard self.spokenActions.launchedURL == nil || VoiceActionIntent.prefersWebsite(text) else {
            throw VoiceDesktopFailure("The app name changed while you spoke. Repeat the request.")
          }
          // Bind the name to the transcript even if the model expands a brand or corrects spelling.
          let launch = DynamicDecision.open(requestedApp, homepage: homepage)
          if VoiceActionIntent.parse(text) == .open {
            guard final else { throw VoiceDesktopFailure("Repeat the request after speech recognition finishes.") }
            let result = try await self.automaticRunner(preparation).run(goal: text, origin: origin, initial: launch)
            guard self.generation == owner, !Task.isCancelled else { return }
            guard case .finished(let message) = result else { throw DynamicPlanner.invalid }
            self.finishSpokenAction(message)
            return
          }
          first = launch
        }
        let outcome: DynamicOutcome
        switch first {
        case .chat: outcome = .chat
        case .guide: outcome = .guide
        case .blocked(let reason): outcome = .finished(reason)
        default:
          guard final else {
            throw VoiceDesktopFailure("Speech recognition didn’t finish. Repeat the request before I act.")
          }
          guard self.screenGuidanceEnabled(), self.explicitManualEvidence == nil,
            !self.invalidatedManualGuidanceScope, self.selectedCaptureSelectionID == nil else {
            throw VoiceDesktopFailure("Enable screen access and clear any selected capture before starting a desktop task.")
          }
          var target = origin
          if self.spokenActions.launchedURL != nil {
            guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleURL?.standardizedFileURL == self.spokenActions.launchedURL?.standardizedFileURL else {
              throw VoiceDesktopFailure("The app changed while you spoke. Please repeat the request.")
            }
            target = app.processIdentifier
          } else if case .open = first {
            // Opening a named app does not need to activate the previous one.
          } else {
            try await self.restoreTaskFocus(origin, owner: owner)
          }
          try Task.checkCancellation()
          guard self.generation == owner else { return }
          let runner = self.automaticRunner(preparation)
          runner.status = { [weak self] status in
            guard let self, self.generation == owner else { return }
            self.automaticTaskStatus = status
          }
          runner.point = { [weak self] rect in
            guard let self, self.generation == owner else { return }
            self.onActionPoint?(CGPoint(x: rect.midX, y: CGDisplayBounds(CGMainDisplayID()).height - rect.midY), owner)
          }
          outcome = try await runner.run(goal: text, origin: target, initial: first, afterLookup: inspectAfterLookup)
        }
        try Task.checkCancellation()
        guard self.generation == owner else { return }
        switch outcome {
        case .finished(let result): self.finishSpokenAction(result)
        case .chat, .guide:
          guard self.practice == nil else { throw VoiceDesktopFailure("The practice task did not request execution.") }
          self.resetAutomaticTask()
          self.turn = nil
          self.busy = false
          self.send(textOverride: text, voiceOnly: voiceOnly, speakAloud: voiceOnly,
            forceGuide: outcome == .guide)
        }
      } catch {
        guard self.generation == owner, !Task.isCancelled else { return }
        self.finishSpokenAction(error is CancellationError
          ? "The target changed. I stopped before continuing." : error.localizedDescription)
      }
    }
  }

  private func restoreTaskFocus(_ origin: pid_t?, owner: UInt64) async throws {
    if guidanceForegroundPID() == ProcessInfo.processInfo.processIdentifier, let origin, origin > 0 {
      try await onPrepareScreenGuidance?(owner, origin)
    }
    try Task.checkCancellation()
    guard generation == owner else { throw CancellationError() }
  }
}
