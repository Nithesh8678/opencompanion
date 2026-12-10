import AppKit
import Combine
import CompanionCore

struct ExplanationOverlayFrames: Sendable, Equatable {
  let stage: CGRect
  let clear: CGRect
}

struct ExplanationOverlayAvailability: Sendable {
  var awake = true
  var sessionActive = true
  var canPresent: Bool { awake && sessionActive }
}

enum ExplanationOverlayLayout {
  static let maximumStageSize = CGSize(width: 620, height: 420)
  static let clearSize = CGSize(width: 74, height: 32)
  static let headerHeight: CGFloat = 44

  static func frames(documentSize: CGSize, visibleFrame: CGRect) -> ExplanationOverlayFrames? {
    guard documentSize.width.isFinite, documentSize.height.isFinite,
      documentSize.width > 0, documentSize.height > 0,
      visibleFrame.origin.x.isFinite, visibleFrame.origin.y.isFinite,
      visibleFrame.size.width.isFinite, visibleFrame.size.height.isFinite,
      visibleFrame.size.width >= 180, visibleFrame.size.height >= 180,
      visibleFrame.maxX.isFinite, visibleFrame.maxY.isFinite
    else { return nil }
    let available = CGSize(
      width: min(maximumStageSize.width, visibleFrame.width - 40),
      height: min(maximumStageSize.height, visibleFrame.height - 88))
    let scale = min(available.width / documentSize.width, available.height / documentSize.height)
    let size = CGSize(
      width: max(min(260, available.width), documentSize.width * scale),
      height: max(min(180, available.height), documentSize.height * scale))
    guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1 else {
      return nil
    }
    let stage = CGRect(
      x: visibleFrame.maxX - size.width - 20, y: visibleFrame.minY + 24,
      width: size.width, height: size.height)
    let clear = CGRect(
      x: (visibleFrame.midX - clearSize.width / 2).rounded(),
      y: visibleFrame.maxY - clearSize.height - 6,
      width: clearSize.width, height: clearSize.height)
    return ExplanationOverlayFrames(stage: stage, clear: clear)
  }
}

/// A compact opaque card owns only its bounded native window. Two-finger
/// scrolling rotates the rendered model; Option-drag remains an alternative.
/// No transparent-pixel mouse holes or event reposting are assumed.
@MainActor final class ExplanationOverlay {
  private weak var model: AppModel?
  private let onClear: @MainActor () -> Void
  private var visualPanel: AnnotationPanel?
  private var clearPanel: AnnotationPanel?
  private var canvas: RetainedCanvasView?
  let boards = LessonBoards()
  var onWritingPoint: ((CGPoint?, UInt64) -> Void)?
  private var writingGeneration: UInt64?
  var lessonFrames: [CGRect] { [visualPanel?.frame].compactMap { $0 } + boards.frames }
  private var writingBeat: UUID?
  private var submittedNotes: [LessonNote] = []
  private var landingDelay: Task<Void, Never>?
  var isWriting: Bool {
    guard let model, writingGeneration == model.taskGeneration else { return false }
    return boards.isWriting || canvas?.lessonWriter?.isWriting == true
      || (model.explanationPresentation?.notes ?? []) != submittedNotes
  }

  /// Give the pointer time to reach a newly narrated part before borrowing it
  /// for lettering. Speech starts immediately and the illustration stays live.
  private func prepareWriting(_ frame: ExplanationPresentation) {
    guard writingBeat != frame.beatID else { return }
    writingBeat = frame.beatID
    landingDelay?.cancel()
    landingDelay = nil
    guard frame.focusID != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      frame.notes != submittedNotes || canvas?.lessonWriter?.isWriting == true
    else { return }
    landingDelay = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(760)) } catch { return }
      guard let self, self.writingBeat == frame.beatID else { return }
      self.landingDelay = nil
      self.scheduleRefresh()
    }
  }

  private func write(_ point: CGPoint?) {
    guard let generation = writingGeneration, generation == model?.taskGeneration else { return }
    onWritingPoint?(
      chrome?.isCollapsed == true && boards.isWriting == false ? nil : point, generation)
  }
  private var orbitController: ExplanationOrbitController?
  private weak var chrome: LessonWindowChrome?
  var onPanelsChanged: (() -> Void)?
  var initialPlacement: ((CGRect, CGRect) -> CGRect)?
  private var retained = false
  private var spatial = false
  var hasPanels: Bool { visualPanel != nil || boards.hasPanels }
  var ownsTurn: Bool {
    !retained && writingGeneration != nil && writingGeneration == model?.taskGeneration
  }
  private var retainedGeneration: UInt64 = 0
  private let observeOrbitInput: Bool
  private var subscriptions = Set<AnyCancellable>()
  private var refreshScheduled = false
  private var availability = ExplanationOverlayAvailability()
  private var displayID: CGDirectDisplayID?
  private(set) var documentID: String?
  private var replayGeneration: UInt64?
  private(set) var presentationLease: UUID?
  private struct NarratedFocus {
    let context: VoiceNarrationContext
    let authority: SceneFocusAuthority
  }
  private var narratedFocus: NarratedFocus?
  private var offeredScenePoint = false
  private var focusReconciliationTask: Task<Void, Never>?
  private var focusReconciliationID: UUID?
  var onSceneFocusPoint: ((SceneFocusAuthority, CGPoint) -> Void)?
  var onSceneFocusEnded: ((SceneFocusAuthority) -> Void)?

  init(
    model: AppModel, observeOrbitInput: Bool = true,
    onClear: @escaping @MainActor () -> Void
  ) {
    self.model = model
    self.observeOrbitInput = observeOrbitInput
    self.onClear = onClear
    model.objectWillChange.sink { [weak self] in
      MainActor.assumeIsolated { self?.scheduleRefresh() }
    }.store(in: &subscriptions)
    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .sink { [weak self] _ in
        MainActor.assumeIsolated {
          if let self, self.onPanelsChanged != nil {
            self.rehome()
            return
          }
          self?.revokeUnavailableSurface()
          self?.dismiss()
        }
      }
      .store(in: &subscriptions)
    let center = NSWorkspace.shared.notificationCenter
    for event in [
      NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
    ] {
      center.publisher(for: event).sink { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if event == NSWorkspace.willSleepNotification {
            self.availability.awake = false
          } else {
            self.availability.sessionActive = false
          }
          if self.onPanelsChanged != nil {
            self.orbitController?.refresh()
          } else {
            self.revokeUnavailableSurface()
            self.dismiss()
          }
        }
      }.store(in: &subscriptions)
    }
    for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
      center.publisher(for: event).sink { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if event == NSWorkspace.didWakeNotification {
            self.availability.awake = true
          } else {
            self.availability.sessionActive = true
          }
          self.orbitController?.refresh()
          self.scheduleRefresh()
        }
      }.store(in: &subscriptions)
    }
  }

  private func rehome() {
    guard let panel = visualPanel, let screen = panel.screen ?? NSScreen.main else { return }
    let area = screen.visibleFrame
    if !area.contains(panel.frame) {
      panel.setFrame(LessonWindowChrome.fitted(panel.frame, in: area), display: true)
    }
    geometryChanged()
  }

  private func geometryChanged() {
    displayID =
      (visualPanel?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
      .uint32Value ?? displayID
    orbitController?.refresh()
    if chrome?.isCollapsed == true {
      endSceneFocus()
      if !boards.isWriting { write(nil) }
    } else {
      canvas?.requestSceneFocusReconciliation()
    }
    onPanelsChanged?()
  }

  /// Retain the rendered surface without letting a later turn drive its clock,
  /// cursor, narration or note stream. The user can still move and orbit it.
  func retainPresentation() {
    guard !retained else { return }
    retained = true
    retainedGeneration = writingGeneration ?? 0
    landingDelay?.cancel()
    landingDelay = nil
    endSceneFocus()
    if let writingGeneration { onWritingPoint?(nil, writingGeneration) }
    writingGeneration = nil
    boards.onWritingPoint = nil
    boards.finishWriting()
    canvas?.onTimeChange = nil
    canvas?.lessonWriter?.finishWriting()
    if let canvas, let documentID {
      canvas.configureClock(
        documentID: documentID, time: canvas.currentTime, playing: false, speed: 1, seekRevision: 0)
    }
    orbitController?.refresh()
  }

  func stopOwnedLesson() {
    if ownsTurn, let documentID {
      model?.explanationSurfaceBecameUnavailable(documentID: documentID)
    }
  }

  private func closeStage() {
    let stopLesson = ownsTurn
    retainPresentation()
    orbitController?.shutdown()
    orbitController = nil
    canvas?.stopDisplayLink()
    canvas = nil
    visualPanel?.orderOut(nil)
    visualPanel?.contentView = nil
    visualPanel?.close()
    visualPanel = nil
    if stopLesson, let documentID {
      model?.explanationSurfaceBecameUnavailable(documentID: documentID)
    }
    onPanelsChanged?()
  }

  func isVisible(documentID: String) -> Bool {
    self.documentID == documentID && visualPanel?.isVisible == true && canvas != nil
  }

  func show(document: SceneDocument, on screen: NSScreen) {
    dismiss()
    guard availability.canPresent else { return }
    retained = false
    documentID = document.id
    if let model, model.replayedDrawingID != nil { replayGeneration = model.taskGeneration }
    presentationLease = UUID()
    displayID =
      (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    // The first streamed scene unit can contain an empty assembly group. Arm
    // observation, but expose neither an empty stage nor a Clear-only window.
    guard Self.hasRenderableContent(document) else { return }
    mount(document: document, on: screen)
  }

  private func mount(document: SceneDocument, on screen: NSScreen) {
    guard availability.canPresent, let lease = presentationLease,
      let frames = ExplanationOverlayLayout.frames(
        documentSize: CGSize(width: document.width, height: document.height),
        visibleFrame: screen.visibleFrame)
    else { return }
    let view = RetainedCanvasView(frame: CGRect(origin: .zero, size: frames.stage.size))
    view.presentation = .passiveOverlay
    writingGeneration = model?.taskGeneration
    model?.lessonWritingPending = { [weak self] in self?.isWriting == true }
    boards.onWritingPoint = { [weak self] point in self?.write(point) }
    view.enableLessonWriting(paused: { [weak self] in
      self?.boards.isWriting == true || self?.landingDelay != nil
    }) {
      [weak self] point in
      guard let self, self.presentationLease == lease else { return }
      self.write(point)
      if point == nil { self.scheduleRefresh() }
    }
    let stage = initialPlacement?(frames.stage, screen.visibleFrame) ?? frames.stage
    let visual = Self.makeVisualPanel(frame: stage, canvas: view)
    let clear =
      onPanelsChanged == nil
      ? Self.makeClearPanel(frame: frames.clear) { [weak self] in
        self?.clearPresentation(lease: lease, documentID: document.id)
      } : nil
    canvas = view
    visualPanel = visual
    clearPanel = clear
    view.onSceneFocusProjectionChanged = { [weak self] projection in
      self?.publishSceneFocus(projection)
    }
    boards.onChange = { [weak self] in self?.onPanelsChanged?() }
    chrome = LessonWindowChrome.install(
      on: visual, title: document.title,
      minimumSize: CGSize(width: 300, height: 210),
      onClose: { [weak self] in
        guard let self, self.presentationLease == lease else { return }
        if self.onPanelsChanged == nil {
          self.clearPresentation(lease: lease, documentID: document.id)
        } else {
          self.closeStage()
        }
      }, onGeometryChange: { [weak self] in self?.geometryChanged() })
    view.setAccessibilityHelp(
      "Swipe with two fingers over this card to rotate the 3D model. Option and drag is also available. Control and Option starts voice."
    )
    orbitController = ExplanationOrbitController(
      canvas: view, panel: visual, observeInput: observeOrbitInput,
      authority: { [weak self] in self?.orbitAuthority() },
      available: { [weak self] in
        guard let self, let model = self.model else { return false }
        return self.availability.canPresent && !model.listening && !model.pushToTalkActive
          && ![
            "Preparing microphone", "Listening", "Finishing speech",
            "Release Control+Option to send",
          ].contains(model.voiceInputState)
      },
      onPhaseChange: { [weak self] phase in
        guard let self, let hint = self.chrome, self.spatial else { return }
        if phase != .passive { self.endSceneFocus() }
        switch phase {
        case .passive: hint.subtitle = "Two-finger swipe to rotate"
        case .armed: hint.subtitle = "Option + drag to rotate"
        case .dragging: hint.subtitle = "Rotating · release Option to finish"
        case .scrolling: hint.subtitle = "Rotating · two-finger swipe"
        }
      })
    refresh()
    visual.orderFrontRegardless()
    clear?.orderFrontRegardless()
    onPanelsChanged?()
    // Visibility starts the native clock only after the view is on screen.
    refresh()
  }

  func dismiss() {
    landingDelay?.cancel()
    landingDelay = nil
    writingBeat = nil
    submittedNotes = []
    canvas?.lessonWriter?.reset()
    boards.onWritingPoint = nil
    boards.onChange = nil
    boards.dismiss()
    if let writingGeneration { onWritingPoint?(nil, writingGeneration) }
    writingGeneration = nil
    endSceneFocus()
    cancelFocusReconciliation()
    orbitController?.shutdown()
    orbitController = nil
    chrome = nil
    spatial = false
    documentID = nil
    replayGeneration = nil
    presentationLease = nil
    displayID = nil
    canvas?.onTimeChange = nil
    canvas?.onSceneFocusProjectionChanged = nil
    canvas?.stopDisplayLink()
    canvas = nil
    for panel in [visualPanel, clearPanel].compactMap({ $0 }) {
      panel.orderOut(nil)
      panel.contentView = nil
      panel.close()
    }
    visualPanel = nil
    clearPanel = nil
  }

  private func revokeUnavailableSurface() {
    guard let documentID else { return }
    model?.explanationSurfaceBecameUnavailable(documentID: documentID)
  }

  func shutdown() {
    subscriptions.removeAll()
    dismiss()
  }

  func clearPresentation(lease: UUID, documentID: String) {
    guard presentationLease == lease, self.documentID == documentID else { return }
    dismiss()
    onClear()
  }

  /// Generated-scene ownership is independent of screen-guidance evidence.
  /// The model selects a part ID; only this mounted native view supplies points.
  func beginSceneFocus(context: VoiceNarrationContext, presentation: ExplanationPresentation) {
    guard context.narrationID == presentation.beatID,
      context.generation == presentation.generation,
      let focusID = presentation.focusID, let lease = presentationLease,
      let model, let canvas, visualPanel?.isVisible == true,
      canvas.renderedDocumentID == presentation.document.id,
      canvas.renderedDocumentRevision == presentation.document.revision,
      let authority = try? SceneFocusAuthority.make(
        presentationLease: lease, generation: context.generation, beatID: presentation.beatID,
        document: presentation.document, focusID: focusID),
      model.explanationFocusIsCurrent(authority), orbitController?.diagnostics.phase == "passive"
    else { return }
    if narratedFocus?.authority != authority {
      endSceneFocus()
      narratedFocus = .init(context: context, authority: authority)
    }
    let projection = canvas.focusPoint(for: focusID)
    publishSceneFocus(projection)
  }

  func endSceneFocus(context: VoiceNarrationContext? = nil) {
    guard let owned = narratedFocus, context == nil || owned.context == context else { return }
    // Revoke before callbacks or resolver cleanup, both of which may reenter.
    cancelFocusReconciliation()
    narratedFocus = nil
    offeredScenePoint = false
    canvas?.clearSceneFocus()
    onSceneFocusEnded?(owned.authority)
  }

  /// A cancelled cursor visit can request one recheck after its current render
  /// stack. Bounds reads stay pure and unavailable points never retain a pose.
  func reconcileSceneFocus(authority: SceneFocusAuthority) {
    guard currentFocusCanvas(authority: authority) != nil, focusReconciliationTask == nil else {
      return
    }
    let id = UUID()
    focusReconciliationID = id
    focusReconciliationTask = Task { @MainActor [weak self] in
      await Task.yield()
      guard let self else { return }
      defer {
        if self.focusReconciliationID == id {
          self.focusReconciliationTask = nil
          self.focusReconciliationID = nil
        }
      }
      guard !Task.isCancelled, self.focusReconciliationID == id,
        let canvas = self.currentFocusCanvas(authority: authority)
      else { return }
      canvas.requestSceneFocusReconciliation()
    }
  }

  private func cancelFocusReconciliation() {
    focusReconciliationID = nil
    focusReconciliationTask?.cancel()
    focusReconciliationTask = nil
  }

  private func currentFocusCanvas(authority: SceneFocusAuthority) -> RetainedCanvasView? {
    guard narratedFocus?.authority == authority, presentationLease == authority.presentationLease,
      availability.canPresent, let model, model.explanationFocusIsCurrent(authority),
      let visualPanel, visualPanel.isVisible, let canvas, canvas.window === visualPanel,
      chrome?.isCollapsed != true, !canvas.isHiddenOrHasHiddenAncestor,
      canvas.renderedDocumentID == authority.documentID,
      canvas.renderedDocumentRevision == authority.documentRevision,
      orbitController?.diagnostics.phase == "passive"
    else { return nil }
    return canvas
  }

  /// A cheap authority/bounds read for the cursor clock. It never captures or
  /// ray-tests; projection changes arrive from the native scene/camera clock.
  func sceneNodeVisitBounds(authority: SceneFocusAuthority) -> CGRect? {
    guard let canvas = currentFocusCanvas(authority: authority), let visualPanel,
      let projection = canvas.currentSceneFocusProjection,
      projection.targetID == authority.focusID,
      projection.documentID == authority.documentID,
      projection.documentRevision == authority.documentRevision,
      projection.generation == authority.generation
    else { return nil }
    return visualPanel.frame
  }

  private func publishSceneFocus(_ projection: SceneFocusProjection?) {
    guard let owned = narratedFocus else { return }
    guard let projection,
      sceneNodeVisitBounds(authority: owned.authority) != nil,
      projection.targetID == owned.authority.focusID,
      projection.documentID == owned.authority.documentID,
      projection.documentRevision == owned.authority.documentRevision,
      projection.generation == owned.authority.generation
    else {
      // A presentation-layer read can briefly fail after the canvas has
      // already cached its first successful point. Reoffer on the next frame
      // once per loss edge, even when the recovered coordinates are identical.
      let lostPoint = offeredScenePoint
      offeredScenePoint = false
      onSceneFocusEnded?(owned.authority)
      if lostPoint { reconcileSceneFocus(authority: owned.authority) }
      return
    }
    offeredScenePoint = true
    onSceneFocusPoint?(owned.authority, projection.globalPoint)
  }

  static func makeVisualPanel(frame: CGRect, canvas: RetainedCanvasView) -> AnnotationPanel {
    canvas.presentation = .passiveOverlay
    canvas.overlayTrayEnabled = true
    canvas.overlayHeaderInset = ExplanationOverlayLayout.headerHeight
    let panel = basePanel(frame: frame)
    panel.title = "OpenCompanion Explanation"
    panel.identifier = NSUserInterfaceItemIdentifier("org.opencompanion.explanation.visual")
    panel.ignoresMouseEvents = false
    panel.acceptsMouseMovedEvents = true
    panel.contentView = canvas
    return panel
  }

  static func makeClearPanel(frame: CGRect, action: @escaping @MainActor () -> Void)
    -> AnnotationPanel
  {
    let panel = basePanel(frame: frame)
    panel.title = "Clear explanation"
    panel.identifier = NSUserInterfaceItemIdentifier("org.opencompanion.explanation.clear")
    panel.ignoresMouseEvents = false
    panel.contentView = ExplanationClearControlView(
      frame: CGRect(origin: .zero, size: frame.size), action: action)
    return panel
  }

  static func basePanel(frame: CGRect) -> AnnotationPanel {
    let panel = AnnotationPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.level = .floating
    panel.sharingType = .none
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    return panel
  }

  private func scheduleRefresh() {
    guard !retained, documentID != nil, !refreshScheduled else { return }
    refreshScheduled = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.refreshScheduled = false
      self.refresh()
    }
  }

  private func refresh() {
    guard let documentID, let model else { return }
    if retained { return }
    if onPanelsChanged != nil, canvas != nil, writingGeneration != model.taskGeneration {
      retainPresentation()
      return
    }
    let activeReplay = model.replayedDrawingID == nil ? nil : model.taskGeneration
    guard replayGeneration == activeReplay, let document = model.explanationDisplayDocument,
      document.id == documentID
    else {
      if onPanelsChanged != nil, canvas != nil { retainPresentation() } else { dismiss() }
      return
    }
    if let owned = narratedFocus, !model.explanationFocusIsCurrent(owned.authority) {
      endSceneFocus()
    }
    guard let canvas else {
      if Self.hasRenderableContent(document),
        let screen = NSScreen.screens.first(where: {
          ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            == displayID
        })
      {
        mount(document: document, on: screen)
      }
      return
    }
    if chrome?.title != document.title { chrome?.title = document.title }
    let spatial = document.nodes.contains { $0.kind == .mesh && $0.spatial3D != nil }
    if self.spatial != spatial {
      self.spatial = spatial
      chrome?.subtitle = spatial ? "Two-finger swipe to rotate" : nil
      canvas.setAccessibilityHelp(
        spatial
          ? "Swipe with two fingers over this card to rotate the 3D model. Option and drag is also available. Control and Option starts voice."
          : "Illustrated explanation. Control and Option starts voice.")
    }
    if replayGeneration != nil {
      // The fresh overlay owns this clock. Seeking an old answer must never
      // move the editor's playhead or inherit a later notebook's paused state.
      canvas.onTimeChange = nil
      canvas.configureClock(
        documentID: document.id, time: 0, playing: !document.animations.isEmpty,
        speed: model.speed, seekRevision: 0)
    } else {
      canvas.onTimeChange = { [weak model] time in model?.playTime = time }
      canvas.configureClock(
        documentID: document.id, time: model.playTime,
        playing: model.playing && !document.animations.isEmpty,
        speed: model.speed, seekRevision: model.seekRevision)
    }
    canvas.lessonFocusID = model.explanationPresentation?.focusID
    let submitted = canvas.render(
      document, time: canvas.currentTime, selectedID: nil,
      presentationGeneration: model.taskGeneration)
    chrome?.bringToFront()
    orbitController?.refresh()
    // This acknowledges native render submission on a mounted visible surface,
    // not GPU completion or acoustic playback. Do not acknowledge pre-mount.
    if submitted, visualPanel?.isVisible == true, let presentation = model.explanationPresentation,
      presentation.document == document
    {
      if presentation.generation == writingGeneration,
        presentation.generation == model.taskGeneration
      {
        prepareWriting(presentation)
        if landingDelay == nil, canvas.lessonWriter?.isWriting != true,
          let panel = visualPanel, let screen = panel.screen
        {
          submittedNotes = presentation.notes
          boards.present(
            presentation.notes, beside: panel.frame, visibleFrame: screen.visibleFrame,
            animated: true)
        }
      }
      model.acknowledgeExplanationRenderSubmitted(presentation)
    }
  }

  private func orbitAuthority() -> ExplanationOrbitState.Authority? {
    guard let lease = presentationLease, let documentID, let displayID, let model,
      spatial, chrome?.isCollapsed != true,
      retained || model.explanationDisplayDocument?.id == documentID,
      NSScreen.screens.contains(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
          == displayID
      })
    else { return nil }
    return .init(
      lease: lease, documentID: documentID,
      generation: retained ? retainedGeneration : model.taskGeneration, displayID: displayID)
  }

  var orbitDiagnostics: ExplanationOrbitDiagnostics? { orbitController?.diagnostics }
  var orbitControllerForAcceptance: ExplanationOrbitController? {
    observeOrbitInput ? nil : orbitController
  }

  static func hasRenderableContent(_ document: SceneDocument) -> Bool {
    ExplanationPlayback.hasRenderableContent(document)
  }
}

@MainActor private final class ExplanationClearControlView: NSView {
  private let action: @MainActor () -> Void

  init(frame: CGRect, action: @escaping @MainActor () -> Void) {
    self.action = action
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NSColor(white: 0.055, alpha: 0.98).cgColor
    layer?.cornerRadius = frame.height / 2
    let button = ExplanationClearButton(title: "Clear", target: self, action: #selector(clear))
    button.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
    button.imagePosition = .imageLeading
    button.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
    button.frame = bounds
    button.autoresizingMask = [.width, .height]
    button.isBordered = false
    button.font = .systemFont(ofSize: 12, weight: .semibold)
    button.contentTintColor = .white
    button.setAccessibilityIdentifier("explanation.clear")
    button.setAccessibilityLabel("Clear explanation")
    button.setAccessibilityHelp(
      "Clear all floating lessons and pictures. Saved documents stay in your library.")
    addSubview(button)
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var needsPanelToBecomeKey: Bool { false }
  @objc private func clear() { action() }
}

@MainActor private final class ExplanationClearButton: NSButton {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var needsPanelToBecomeKey: Bool { false }
}
